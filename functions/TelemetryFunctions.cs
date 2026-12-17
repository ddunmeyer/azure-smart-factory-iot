using System.Text.Json;
using Azure.Messaging.EventHubs;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.Logging;

namespace SmartFactory.Functions;

/// <summary>
/// Simulator: Timer trigger -> Event Hub "iot-telemetry" -> Event Hub trigger (consumer group cg-logger).
/// Ingest API: HTTP trigger -> Event Hub "iot-telemetry" (read by the same consumers).
/// </summary>
public class TelemetryFunctions(ILogger<TelemetryFunctions> logger)
{
    private static readonly string[] Devices = ["pump-101", "pump-102", "motor-500"];

    // Every 30 seconds, one reading per simulated device.
    // A Timer trigger has no output of its own: the [EventHubOutput] binding on the
    // return value is what actually sends the events (each array item = one event).
    // Turn the simulator off without redeploying: app setting AzureWebJobs.GenerateTelemetry.Disabled = true
    [Function("GenerateTelemetry")]
    [EventHubOutput("iot-telemetry", Connection = "EventHubConnection")]
    public string[] GenerateTelemetry([TimerTrigger("*/30 * * * * *")] TimerInfo timer)
    {
        var now = DateTimeOffset.UtcNow;
        var events = Devices.Select(id => JsonSerializer.Serialize(new Telemetry
        {
            DeviceId = id,
            Temperature = Math.Round(60 + Random.Shared.NextDouble() * 40, 1),   // 60-100
            Pressure = Math.Round(90 + Random.Shared.NextDouble() * 40, 1),      // 90-130
            Vibration = Math.Round(1 + Random.Shared.NextDouble() * 9, 1),       // 1-10
            Rpm = Random.Shared.Next(2200, 3200),
            Timestamp = now
        }, Json.Options)).ToArray();

        logger.LogInformation("[Telemetry] Timer sent {Count} telemetry events to iot-telemetry", events.Length);
        return events;
    }

    // POST /api/telemetry   body: {"deviceId":"motor-500","temperature":83.5,"pressure":110,"vibration":5.7,"rpm":2800}
    [Function("IngestTelemetry")]
    public async Task<IngestTelemetryOutput> IngestTelemetry(
        [HttpTrigger(AuthorizationLevel.Function, "post", Route = "telemetry")] HttpRequest req)
    {
        Telemetry? t = null;
        try
        {
            t = await req.ReadFromJsonAsync<Telemetry>(Json.Options);
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException)
        {
            logger.LogWarning("[Ingest] Rejected telemetry: invalid JSON ({Error})", ex.Message);
        }

        if (t is null || string.IsNullOrWhiteSpace(t.DeviceId))
        {
            return new IngestTelemetryOutput
            {
                HttpResponse = new BadRequestObjectResult(new { error = "JSON body with 'deviceId' is required" })
            };
        }

        if (t.Timestamp == default) t.Timestamp = DateTimeOffset.UtcNow;

        logger.LogInformation("[Ingest] Ingested reading from {DeviceId}: temp={Temperature}", t.DeviceId, t.Temperature);
        return new IngestTelemetryOutput
        {
            Event = JsonSerializer.Serialize(t, Json.Options),
            HttpResponse = new ObjectResult(new { message = "Telemetry accepted", t.DeviceId })
            { StatusCode = StatusCodes.Status202Accepted }
        };
    }

    // Reads the whole stream through its OWN consumer group (cg-logger), in batches.
    // Event Hubs does not delete events after they are read; this function just moves
    // its checkpoint (stored in the Function App's storage account) forward.
    [Function("ProcessTelemetry")]
    public void ProcessTelemetry(
        [EventHubTrigger("iot-telemetry", Connection = "EventHubConnection", ConsumerGroup = "cg-logger")] EventData[] events)
    {
        logger.LogInformation("[Telemetry] ProcessTelemetry received a batch of {Count} event(s)", events.Length);
        foreach (var e in events)
        {
            logger.LogInformation(
                "[Telemetry] seq={SequenceNumber} enqueued={EnqueuedTime:O} body={Body}",
                e.SequenceNumber, EnqueuedTimeOf(e), e.EventBody.ToString());
        }
    }

    // Workaround: in the isolated worker the "x-opt-enqueued-time" annotation arrives as a
    // System.DateTime, but EventData.EnqueuedTime (Azure.Messaging.EventHubs 5.11.x) can only
    // unbox a DateTimeOffset and throws InvalidCastException. Read the annotation directly.
    private static DateTimeOffset? EnqueuedTimeOf(EventData e)
    {
        try
        {
            return e.EnqueuedTime;
        }
        catch (InvalidCastException)
        {
            if (e.SystemProperties.TryGetValue("x-opt-enqueued-time", out var value))
            {
                return value switch
                {
                    DateTimeOffset dto => dto,
                    DateTime dt => new DateTimeOffset(DateTime.SpecifyKind(dt, DateTimeKind.Utc)),
                    _ => null
                };
            }
            return null;
        }
    }
}

public class IngestTelemetryOutput
{
    [EventHubOutput("iot-telemetry", Connection = "EventHubConnection")]
    public string? Event { get; set; }

    [HttpResult]
    public IActionResult HttpResponse { get; set; } = new OkResult();
}
