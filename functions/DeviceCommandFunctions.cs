using System.Text.Json;
using Azure.Messaging.ServiceBus;
using Microsoft.AspNetCore.Http;
using Microsoft.AspNetCore.Mvc;
using Microsoft.Azure.Functions.Worker;
using Microsoft.Extensions.Logging;

namespace SmartFactory.Functions;

/// <summary>
/// Device commands: HTTP trigger -> Service Bus queue "device-commands" -> Service Bus trigger.
/// </summary>
public class DeviceCommandFunctions(ILogger<DeviceCommandFunctions> logger)
{
    // POST /api/device-command   body: {"deviceId":"pump-101","command":"RESTART"}
    [Function("SendDeviceCommand")]
    public async Task<SendDeviceCommandOutput> SendDeviceCommand(
        [HttpTrigger(AuthorizationLevel.Function, "post", Route = "device-command")] HttpRequest req)
    {
        DeviceCommand? cmd = null;
        try
        {
            cmd = await req.ReadFromJsonAsync<DeviceCommand>(Json.Options);
        }
        catch (Exception ex) when (ex is JsonException or InvalidOperationException)
        {
            logger.LogWarning("Rejected request: body is not valid JSON ({Error})", ex.Message);
        }

        if (cmd is null || string.IsNullOrWhiteSpace(cmd.DeviceId) || string.IsNullOrWhiteSpace(cmd.Command))
        {
            // No Message set -> nothing is written to Service Bus.
            return new SendDeviceCommandOutput
            {
                HttpResponse = new BadRequestObjectResult(new { error = "JSON body with 'deviceId' and 'command' is required" })
            };
        }

        cmd.CommandId = "CMD-" + Guid.NewGuid().ToString("N")[..8].ToUpperInvariant();
        cmd.Command = cmd.Command.Trim().ToUpperInvariant();
        cmd.Status = "QUEUED";
        cmd.QueuedAt = DateTimeOffset.UtcNow;

        logger.LogInformation("[Commands] Command {CommandId} {Command} queued for {DeviceId}",
            cmd.CommandId, cmd.Command, cmd.DeviceId);

        return new SendDeviceCommandOutput
        {
            Message = JsonSerializer.Serialize(cmd, Json.Options),
            HttpResponse = new ObjectResult(new
            {
                message = "Command accepted",
                cmd.CommandId,
                cmd.DeviceId,
                cmd.Command
            })
            { StatusCode = StatusCodes.Status202Accepted }
        };
    }

    // Fires once per message on the "device-commands" queue (Peek-Lock).
    // Returning normally completes the message; throwing abandons it, and after
    // MaxDeliveryCount attempts Service Bus moves it to the dead-letter queue.
    [Function("ProcessDeviceCommand")]
    public void ProcessDeviceCommand(
        [ServiceBusTrigger("device-commands", Connection = "ServiceBusConnection")] ServiceBusReceivedMessage message)
    {
        var cmd = JsonSerializer.Deserialize<DeviceCommand>(message.Body.ToString(), Json.Options)
                  ?? throw new InvalidOperationException("Empty command message");

        logger.LogInformation(
            "[Commands] Received {CommandId} {Command} for {DeviceId} (MessageId={MessageId}, DeliveryCount={DeliveryCount})",
            cmd.CommandId, cmd.Command, cmd.DeviceId, message.MessageId, message.DeliveryCount);

        switch (cmd.Command)
        {
            case "RESTART":
                logger.LogInformation("[Commands] Restarting device {DeviceId}... done", cmd.DeviceId);
                break;
            case "SHUTDOWN":
                logger.LogInformation("[Commands] Shutting down device {DeviceId}... done", cmd.DeviceId);
                break;
            case "FAIL":
                // Simulates a device that never answers. Used to demonstrate retries + dead-lettering.
                logger.LogError("[Commands] Device {DeviceId} did not respond (attempt {DeliveryCount})",
                    cmd.DeviceId, message.DeliveryCount);
                throw new InvalidOperationException($"Device {cmd.DeviceId} did not respond");
            default:
                logger.LogWarning("[Commands] Unknown command {Command} for {DeviceId}; ignoring", cmd.Command, cmd.DeviceId);
                break;
        }
    }
}

/// <summary>Two outputs from one function: an HTTP response and (optionally) a Service Bus message.</summary>
public class SendDeviceCommandOutput
{
    [ServiceBusOutput("device-commands", Connection = "ServiceBusConnection")]
    public string? Message { get; set; }

    [HttpResult]
    public IActionResult HttpResponse { get; set; } = new OkResult();
}
