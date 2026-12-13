using System.Net.WebSockets;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

internal static class SyncTransportHelpers
{
    public static readonly int[] RetryBackoffSeconds = [2, 5, 15, 30, 60, 300];

    public static string FormatHost(string host) => host.Contains(':') ? $"[{host}]" : host;

    public static bool IsLowerHex(string? value, int expectedLength) =>
        value is not null
        && value.Length == expectedLength
        && value.All(c => c is >= '0' and <= '9' or >= 'a' and <= 'f');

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

    public static void AddLanAuthHeaders(
        HttpRequestMessage request, string method, string rawTarget,
        string deviceId, string spaceId, long keyEpoch, int localPort, byte[] lanAuthKey)
    {
        var ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();
        request.Headers.Add("X-PurePaste-Protocol", "3");
        request.Headers.Add("X-Device-Id", deviceId);
        request.Headers.Add("X-Space-Id", spaceId);
        request.Headers.Add("X-Key-Epoch", keyEpoch.ToString());
        request.Headers.Add("X-Timestamp", ts);
        request.Headers.Add("X-Lan-Port", localPort.ToString());
        request.Headers.Add("X-Lan-Signature", SyncCrypto.LanHmacSignature(
            method, rawTarget, ts, deviceId, spaceId, keyEpoch, lanAuthKey));
    }

    public static (T Parsed, List<byte[]> Sidecars) DecodeSyncBundle<T>(
        byte[] rawBody, string? contentType, Func<T, IReadOnlyList<LanSidecarBlobMeta>> selectMeta, string invalidErrorCode)
    {
        var isBundle = contentType is not null
            && contentType.StartsWith(ProtocolV3Constants.SyncBundleContentType, StringComparison.OrdinalIgnoreCase);
        var jsonBytes = isBundle ? SyncBundleCodec.ExtractJsonPrefix(rawBody) : rawBody;
        var parsed = JsonSerializer.Deserialize<T>(jsonBytes, ProtocolV3Constants.JsonOptions)
            ?? throw new InvalidDataException(invalidErrorCode);
        if (!isBundle) return (parsed, []);
        var (_, sidecars) = SyncBundleCodec.Decode(rawBody, selectMeta(parsed).Select(s => s.CiphertextBytes).ToArray());
        return (parsed, sidecars);
    }

    public static async Task<HashSet<string>> IngestSidecarBlobsAsync(
        SyncStore store, BlobTransferRuntime blobs,
        IReadOnlyList<LanSidecarBlobMeta> metas, IReadOnlyList<byte[]> ciphers,
        string spaceId, long keyEpoch, DerivedKeys keys, CancellationToken ct)
    {
        var readyPrimaryKeys = new HashSet<string>(StringComparer.Ordinal);
        var seenBlobIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var count = Math.Min(metas.Count, ciphers.Count);
        for (var i = 0; i < count; i++)
        {
            var meta = metas[i];
            if (!seenBlobIds.Add(meta.BlobId)) continue;
            var cipher = ciphers[i];
            try
            {
                if (SyncCrypto.Sha256Hex(cipher) != meta.ChunkSha256.ToLowerInvariant()) continue;
                var allRefs = await store.BlobsByBlobIdAsync(meta.BlobId, ct);
                if (allRefs.Count == 0) continue;

                // 跳过已落盘的重复 sidecar，并对可选共享图标（source_icon）仅落盘并批量回填一次，彻底消除 O(N×M) 写放大
                var optionalDone = false;
                foreach (var blob in allRefs)
                {
                    if (blob.LocalAvailable && !string.IsNullOrWhiteSpace(blob.LocalPath) && File.Exists(blob.LocalPath))
                        continue;
                    if (blob.Optional)
                    {
                        if (optionalDone) continue;
                        await blobs.IngestSidecarBlobAsync(blob, cipher, spaceId, keyEpoch, keys, ct);
                        optionalDone = true;
                        continue;
                    }
                    await blobs.IngestSidecarBlobAsync(blob, cipher, spaceId, keyEpoch, keys, ct);
                    // 仅主内容 Blob（optional == false）触发就绪与自动写回，隔离 source_icon 避免误覆写剪贴板
                    readyPrimaryKeys.Add(blob.SyncKey);
                }
            }
            catch { }
        }
        return readyPrimaryKeys;
    }

    public static async Task<int> ApplyLanAcksAsync(
        SyncStore store, IEnumerable<LanSyncAckItem> acks, string targetId, Action<string>? onComplete, CancellationToken ct)
    {
        var ts = Rfc3339Milliseconds.Now();
        var updated = 0;
        foreach (var ack in acks)
        {
            var si = await store.GetSyncItemByItemKeyAsync(ack.ItemKey, ct);
            if (si is null) continue;
            var old = await store.GetTargetAsync(si.SyncKey, targetId, ct);
            var nextPushedSeq = ack.ConfirmedContent == "complete"
                ? Math.Max(old?.PushedLocalSeq ?? 0, si.LocalSeq)
                : (old?.PushedLocalSeq ?? 0);
            await store.UpsertTargetAsync((old ?? new SyncItemTargetRecord(
                si.SyncKey, targetId, ack.ConfirmedContent, nextPushedSeq, 0, false, null, 0, null, ts)) with
            {
                ConfirmedContent = ack.ConfirmedContent,
                PushedLocalSeq = nextPushedSeq,
                PendingCompleteAck = false,
                LastError = null,
                UpdatedAt = ts,
            }, ct);
            if (ack.ConfirmedContent == "complete")
                onComplete?.Invoke(si.SyncKey);
            updated++;
        }
        return updated;
    }

    public static async Task<DownloadedBlobChunk> ReadDownloadedChunkAsync(
        HttpResponseMessage response, Action<int>? onBytesRead, CancellationToken ct)
    {
        var declaredLen = response.Headers.TryGetValues("X-Chunk-Length", out var lVals)
            && int.TryParse(lVals.FirstOrDefault(), out var parsedLen)
            ? parsedLen : -1;
        await using var stream = await response.Content.ReadAsStreamAsync(ct);
        var bytes = await BlobTransferRuntime.ReadStreamWithProgressAsync(stream, declaredLen, onBytesRead, ct);
        var len = declaredLen >= 0 ? declaredLen : bytes.Length;
        var sha = response.Headers.TryGetValues("X-Chunk-Sha256", out var sVals)
            ? (sVals.FirstOrDefault() ?? "").ToLowerInvariant()
            : "";
        return new DownloadedBlobChunk(bytes, len, sha);
    }

    /// <summary>等待信号量或超时；由信号唤醒时返回 true，超时返回 false。</summary>
    public static async Task<bool> WaitSignalOrDelayAsync(SemaphoreSlim signal, TimeSpan delay, CancellationToken ct)
    {
        using var linked = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var waitSignal = signal.WaitAsync(linked.Token);
        var timer = Task.Delay(delay, linked.Token);
        var winner = await Task.WhenAny(waitSignal, timer);
        linked.Cancel();
        try { await winner; }
        catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
        catch (OperationCanceledException) { }
        return winner == waitSignal;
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

    /// <summary>对同批次 member 条目做轻量不动点合并，避免 Hub/LAN 倒序拉取导致多跳背书链（A→B→C→D）在同批内漏加。</summary>
    public static async Task ApplyMemberFixedPointAsync<T>(
        IReadOnlyList<T> members,
        Func<T, Task<bool>> tryApply)
    {
        if (members.Count == 0) return;
        var pending = new List<T>(members);
        while (pending.Count > 0)
        {
            var nextPending = new List<T>();
            var progressed = false;
            foreach (var item in pending)
            {
                if (await tryApply(item))
                    progressed = true;
                else
                    nextPending.Add(item);
            }
            if (!progressed || nextPending.Count == 0) break;
            pending = nextPending;
        }
    }
}
