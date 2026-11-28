using System.Text.Json;
using System.Text.Json.Serialization;

namespace SendWave.Core;

public static class ProtocolVersion
{
    public const int Current = 2;
}

public enum PortalEdge
{
    Left,
    Right,
    Top
}

public enum PortalAnimMode
{
    AuroraIsland,
    LiquidGlassMerge
}

public enum PortalPeerStatus
{
    Online,
    Offline,
    Busy
}

public sealed record PortalPeerArrangement(
    [property: JsonPropertyName("edge")] string Edge = "left",
    [property: JsonPropertyName("slotOrder")] int SlotOrder = 0
)
{
    public double NormalizedYCenter(int totalInEdge)
    {
        int count = Math.Max(1, totalInEdge);
        int clamped = Math.Clamp(SlotOrder, 0, count - 1);
        return (clamped + 0.5) / count;
    }
}

public sealed record ShareFileMeta(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("size")] long Size,
    [property: JsonPropertyName("mime")] string Mime,
    [property: JsonPropertyName("thumbnail")] string? Thumbnail = null
);

public sealed record ShareOfferPayload(
    [property: JsonPropertyName("transferId")] string TransferId,
    [property: JsonPropertyName("senderId")] string SenderId,
    [property: JsonPropertyName("senderName")] string? SenderName,
    [property: JsonPropertyName("targets")] List<string> Targets,
    [property: JsonPropertyName("files")] List<ShareFileMeta> Files,
    [property: JsonPropertyName("animMode")] string? AnimMode = "aurora_island",
    [property: JsonPropertyName("clipboardText")] string? ClipboardText = null
);

public sealed record OfferAcceptPayload(
    [property: JsonPropertyName("transferId")] string TransferId,
    [property: JsonPropertyName("deviceId")] string DeviceId,
    [property: JsonPropertyName("acceptedFileIds")] List<string> AcceptedFileIds,
    [property: JsonPropertyName("resumeOffsets")] Dictionary<string, long> ResumeOffsets
);

public sealed record HistoryEvent(
    [property: JsonPropertyName("eventId")] string EventId,
    [property: JsonPropertyName("deviceId")] string DeviceId,
    [property: JsonPropertyName("logicalClock")] ulong LogicalClock,
    [property: JsonPropertyName("wallTimeMs")] long WallTimeMs,
    [property: JsonPropertyName("transferId")] string TransferId,
    [property: JsonPropertyName("senderId")] string SenderId,
    [property: JsonPropertyName("senderName")] string SenderName,
    [property: JsonPropertyName("targetIds")] List<string> TargetIds,
    [property: JsonPropertyName("fileSummary")] string FileSummary,
    [property: JsonPropertyName("totalBytes")] long TotalBytes,
    [property: JsonPropertyName("fileCount")] int FileCount,
    [property: JsonPropertyName("status")] string Status,
    [property: JsonPropertyName("direction")] string Direction
);

public sealed record AnimSyncSnapshot(
    [property: JsonPropertyName("state")] string State,
    [property: JsonPropertyName("progress")] double Progress,
    [property: JsonPropertyName("y")] double Y,
    [property: JsonPropertyName("gradientPhaseSeed")] double GradientPhaseSeed,
    [property: JsonPropertyName("mode")] string? Mode = null,
    [property: JsonPropertyName("deviceId")] string? DeviceId = null,
    [property: JsonPropertyName("fileCount")] int? FileCount = null
);

public static class PortalProtocolCodec
{
    public static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull
    };

    public static string EncodeEnvelope<T>(string type, T payload, int version = ProtocolVersion.Current)
    {
        var node = JsonSerializer.SerializeToNode(payload, JsonOptions)!.AsObject();
        node["v"] = version;
        node["type"] = type;
        return node.ToJsonString();
    }

    public static (int Version, string Type, JsonElement Payload)? DecodeEnvelope(string json)
    {
        if (string.IsNullOrWhiteSpace(json)) return null;
        try
        {
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            int version = root.TryGetProperty("v", out var vEl) && vEl.TryGetInt32(out var v)
                ? v
                : ProtocolVersion.Current;
            if (version < 1 || version > ProtocolVersion.Current) return null;
            if (!root.TryGetProperty("type", out var tEl) || string.IsNullOrWhiteSpace(tEl.GetString())) return null;
            var payload = root.TryGetProperty("payload", out var pEl) ? pEl.Clone() : root.Clone();
            return (version, tEl.GetString()!, payload);
        }
        catch
        {
            return null;
        }
    }

    public static string SanitizeFileName(string rawName)
    {
        var normalized = rawName.Replace('\\', '/');
        var last = normalized.Split('/', StringSplitOptions.RemoveEmptyEntries).LastOrDefault() ?? string.Empty;
        var filtered = new string(last.Trim().Where(ch => ch >= 0x20 && ch != ':' && ch != '\u007F').ToArray());
        while (filtered.StartsWith('.')) filtered = filtered[1..];
        if (string.IsNullOrWhiteSpace(filtered) || filtered is "." or "..") return "portal_file";
        return filtered.Length > 180 ? filtered[..180] : filtered;
    }
}

