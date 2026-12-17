using System.Text.Json;

namespace SmartFactory.Functions;

/// <summary>Shared JSON settings: camelCase on the wire, case-insensitive when reading.</summary>
public static class Json
{
    public static readonly JsonSerializerOptions Options = new(JsonSerializerDefaults.Web);
}

/// <summary>A command for a device. Travels through the Service Bus queue "device-commands".</summary>
public sealed class DeviceCommand
{
    public string? CommandId { get; set; }
    public string DeviceId { get; set; } = "";
    public string Command { get; set; } = "";
    public string? Status { get; set; }
    public DateTimeOffset? QueuedAt { get; set; }
}

/// <summary>One sensor reading. Travels through the Event Hub "iot-telemetry".</summary>
public sealed class Telemetry
{
    public string DeviceId { get; set; } = "";
    public double Temperature { get; set; }
    public double Pressure { get; set; }
    public double Vibration { get; set; }
    public int Rpm { get; set; }
    public DateTimeOffset Timestamp { get; set; }
}

/// <summary>An actionable alert. Travels through the Service Bus queue "equipment-alerts".</summary>
public sealed class EquipmentAlert
{
    public string AlertId { get; set; } = "";
    public string DeviceId { get; set; } = "";
    public string Severity { get; set; } = "";   // WARNING (85-94.9) or CRITICAL (95+)
    public string Type { get; set; } = "HIGH_TEMPERATURE";
    public double Temperature { get; set; }
    public double Threshold { get; set; }
    public DateTimeOffset ReadingTimestamp { get; set; }
    public long SourceSequenceNumber { get; set; }
    public DateTimeOffset CreatedAt { get; set; }
}
