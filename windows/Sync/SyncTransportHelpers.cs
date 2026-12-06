using System.Net.WebSockets;
using System.Text.Json;

namespace PurePaste.Sync;

internal static class SyncTransportHelpers
{
    public static readonly int[] RetryBackoffSeconds = [2, 5, 15, 30, 60, 300];

    public static string FormatHost(string host) => host.Contains(':') ? $"[{host}]" : host;

    public static bool IsLowerHex(string? value, int expectedLength) =>
        value is not null
        && value.Length == expectedLength
        && value.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

    public static string CompressRanges(IEnumerable<int> indices)
    {
        var values = indices.Distinct().Order().ToArray();
        if (values.Length == 0) return string.Empty;
        var parts = new List<string>();
        var start = values[0];
        var end = start;
        foreach (var value in values.Skip(1))
        {
            if (value == end + 1)
            {
                end = value;
                continue;
            }
            parts.Add(start == end ? start.ToString() : $"{start}-{end}");
            start = end = value;
        }
        parts.Add(start == end ? start.ToString() : $"{start}-{end}");
        return string.Join(',', parts);
    }

    public static HashSet<int> ParseRangesStrict(string text, int count)
    {
        var result = new HashSet<int>();
        if (string.IsNullOrEmpty(text)) return result;
        foreach (var part in text.Split(','))
        {
            var bounds = part.Split('-', 2);
            if (!int.TryParse(bounds[0], out var start) || start < 0 || start >= count)
                throw new InvalidDataException("invalid_uploaded_ranges");
            var end = bounds.Length == 1
                ? start
                : int.TryParse(bounds[1], out var parsed)
                    ? parsed
                    : throw new InvalidDataException("invalid_uploaded_ranges");
            if (end < start || end >= count)
                throw new InvalidDataException("invalid_uploaded_ranges");
            for (var index = start; index <= end; index++)
            {
                if (!result.Add(index))
                    throw new InvalidDataException("invalid_uploaded_ranges");
            }
        }
        return result;
    }

    public static async Task MonitorActivityAsync(ActivityClock clock, CancellationTokenSource linked, int timeoutSeconds = 30)
    {
        try
        {
            while (!linked.IsCancellationRequested)
            {
                await Task.Delay(1000, linked.Token);
                if (clock.Idle > TimeSpan.FromSeconds(timeoutSeconds))
                {
                    linked.Cancel();
                    break;
                }
            }
        }
        catch (OperationCanceledException) { }
    }

    public static async Task<JsonDocument?> ReceiveWebSocketJsonAsync(
        WebSocket socket, CancellationToken ct, int maxBytes = 2 * 1024 * 1024)
    {
        using var memory = new MemoryStream();
        var buffer = new byte[65536];
        while (true)
        {
            var result = await socket.ReceiveAsync(buffer, ct);
            if (result.MessageType == WebSocketMessageType.Close)
            {
                if (socket.State == WebSocketState.CloseReceived)
                    await socket.CloseAsync(WebSocketCloseStatus.NormalClosure, "", ct);
                return null;
            }
            await memory.WriteAsync(buffer.AsMemory(0, result.Count), ct);
            if (memory.Length > maxBytes)
            {
                await socket.CloseAsync(WebSocketCloseStatus.MessageTooBig, "message_too_big", ct);
                throw new InvalidDataException("ws_message_too_large");
            }
            if (result.EndOfMessage) break;
        }
        return JsonDocument.Parse(memory.ToArray());
    }
}

public sealed class ActivityClock
{
    private long _ticks = DateTime.UtcNow.Ticks;
    public void Touch() => Interlocked.Exchange(ref _ticks, DateTime.UtcNow.Ticks);
    public TimeSpan Idle => DateTime.UtcNow - new DateTime(Interlocked.Read(ref _ticks), DateTimeKind.Utc);
}

public sealed class ActivityStreamContent : HttpContent
{
    private readonly Stream _source;
    public ActivityClock Activity { get; } = new();

    public ActivityStreamContent(Stream source) => _source = source;

    protected override bool TryComputeLength(out long length)
    {
        length = _source.Length;
        return true;
    }

    protected override Task SerializeToStreamAsync(Stream stream, System.Net.TransportContext? context) =>
        SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override async Task SerializeToStreamAsync(
        Stream stream, System.Net.TransportContext? context, CancellationToken cancellationToken)
    {
        var buffer = new byte[65536];
        while (true)
        {
            var read = await _source.ReadAsync(buffer, cancellationToken);
            if (read == 0) break;
            Activity.Touch();
            await stream.WriteAsync(buffer.AsMemory(0, read), cancellationToken);
            Activity.Touch();
        }
    }
}
