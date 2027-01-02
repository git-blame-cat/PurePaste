using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text.Json;
using PurePaste.Crypto;
using PurePaste.Storage;

namespace PurePaste.Sync;

public sealed record BlobChunkManifest(int Index, int Length, string Sha256);
public sealed record DownloadedBlobChunk(byte[] Bytes, int DeclaredLength, string DeclaredSha256);
public sealed record BlobDownloadResult(string PublishedPath, string[]? ExternalPaths = null);

/// <summary>
/// Protocol Suite v3 零拷贝 4 MiB 分块传输引擎：
/// - 上传与 LAN 直读：按 offset FileStream.Seek 即时读单块 -> 块级明文 SHA-256 防毒丸复核 -> 确定性 HKDF nonce 即时加密（零双份密文落盘）；
/// - 下载：LAN 4 路并发 / Hub 2 路并发 + 块级密文 SHA-256 + AEAD AAD + 整文件 SHA-256 + blob_id 校验 + 原子发布；
/// - 维护内存 Stage 2 LiveTransferState 供卡片和传输中心实时展示。
/// </summary>
public sealed class BlobTransferRuntime
{
    /// <summary>0.5s 滑动窗口实时速率计（零性能开销，消除从 t=0 全程平均导致的两端偏差与迟钝响应）。</summary>
    private sealed class SlidingSpeedMeter(long windowMs = 500)
    {
        private readonly Queue<(long TimeMs, long Bytes)> _samples = new(16);
        private (long TimeMs, long Bytes) _last;
        private bool _started;

        public long Sample(long nowMs, long totalBytes)
        {
            if (!_started)
            {
                _started = true;
                _last = (nowMs, 0);
                _samples.Enqueue(_last);
            }
            if (nowMs - _last.TimeMs >= 40)
            {
                _last = (nowMs, totalBytes);
                _samples.Enqueue(_last);
            }
            while (_samples.Count >= 2)
            {
                var first = _samples.Peek();
                // 检查队首的下一个采样是否已超过 windowMs，仅保留紧贴窗口左边界的锚点
                using var e = _samples.GetEnumerator();
                e.MoveNext();
                e.MoveNext();
                if (nowMs - e.Current.TimeMs >= windowMs) _samples.Dequeue();
                else break;
            }
            var anchor = _samples.Peek();
            var dtMs = nowMs - anchor.TimeMs;
            if (dtMs < 50) return 0;
            var delta = Math.Max(0, totalBytes - anchor.Bytes);
            return (long)(delta / (dtMs / 1000.0));
        }
    }

    private sealed class LanServeTracker
    {
        public readonly HashSet<int> StartedChunks = [];
        public readonly HashSet<int> ServedChunks = [];
        public readonly SlidingSpeedMeter Speed = new();
        public long ServedBytes;
        public long LastPublishMs = -1000;
        public long LastActivityMs;
        public int IdleTimeoutMs = 4000;
        public bool WatchdogRunning;
        public readonly Stopwatch Watch = Stopwatch.StartNew();
        public CancellationTokenSource? CleanupCts;
    }

    private readonly string _dataRoot;
    private readonly SyncStore _store;
    private readonly ConcurrentDictionary<string, LiveTransferState> _active = new(StringComparer.Ordinal);
    private readonly Dictionary<string, HashSet<CancellationTokenSource>> _activeCts = new(StringComparer.Ordinal);
    private readonly object _ctsLock = new();
    private readonly Dictionary<string, LanServeTracker> _lanServeTrackers = new(StringComparer.Ordinal);
    private readonly object _lanServeLock = new();
    private readonly Action<string>? _onProgressUpdated;
    private readonly Action? _onTransferStateChanged;

    public BlobTransferRuntime(
        string dataRoot,
        SyncStore store,
        Action<string>? onProgressUpdated = null,
        Action? onTransferStateChanged = null)
    {
        _dataRoot = dataRoot;
        _store = store;
        _onProgressUpdated = onProgressUpdated;
        _onTransferStateChanged = onTransferStateChanged;
    }

    public IReadOnlyList<LiveTransferState> SnapshotTransfers() =>
        _active.Values.OrderByDescending(t => t.UpdatedAtMs).Take(50).ToArray();

    public LiveTransferState? ActiveTransferFor(string syncKey) =>
        _active.Values.FirstOrDefault(t => t.SyncKey == syncKey && t.State is "running" or "pending");

    /// <summary>核验标记 local_available=1 的本地源文件是否仍可读（常规文件存在）。</summary>
    public static bool IsLocalBlobReadable(SyncItemBlobRecord blob) =>
        blob.LocalAvailable && !string.IsNullOrWhiteSpace(blob.LocalPath) && File.Exists(blob.LocalPath);

    /// <summary>清理传输中心所有已完成与失败记录，保留进行中任务。</summary>
    public int ClearFinished()
    {
        var removed = 0;
        foreach (var kv in _active.ToArray())
        {
            if (kv.Value.State is "completed" or "failed" && _active.TryRemove(kv.Key, out _)) removed++;
        }
        if (removed > 0) _onTransferStateChanged?.Invoke();
        return removed;
    }

    private void Publish(LiveTransferState state)
    {
        var isTransition = !_active.TryGetValue(state.TransferId, out var prev)
            || prev.State != state.State
            || prev.Direction != state.Direction
            || prev.SourceKind != state.SourceKind;
        _active[state.TransferId] = state with { UpdatedAtMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() };
        // 状态跃迁（开始/完成/失败/取消）触发列表重载，纯进度推进仅通知单卡原地刷新
        if (isTransition) _onTransferStateChanged?.Invoke();
        else _onProgressUpdated?.Invoke(state.SyncKey);
    }

    private void RemoveTransfer(string transferId)
    {
        if (_active.TryRemove(transferId, out _)) _onTransferStateChanged?.Invoke();
    }

    private CancellationTokenSource LinkTransferCts(string syncKey, CancellationToken outerCt)
    {
        var linked = CancellationTokenSource.CreateLinkedTokenSource(outerCt);
        lock (_ctsLock)
        {
            if (!_activeCts.TryGetValue(syncKey, out var set))
            {
                set = [];
                _activeCts[syncKey] = set;
            }
            set.Add(linked);
        }
        return linked;
    }

    private void UnlinkTransferCts(string syncKey, CancellationTokenSource linked)
    {
        lock (_ctsLock)
        {
            if (_activeCts.TryGetValue(syncKey, out var set))
            {
                set.Remove(linked);
                if (set.Count == 0) _activeCts.Remove(syncKey);
            }
        }
        linked.Dispose();
    }

    /// <summary>立即取消指定条目的全部活跃上传/下载（直断在途 HTTP 请求并移除进度条）。</summary>
    public void CancelBySyncKey(string syncKey)
    {
        CancellationTokenSource[] toCancel = [];
        lock (_ctsLock)
        {
            if (_activeCts.Remove(syncKey, out var set))
                toCancel = [.. set];
        }
        foreach (var cts in toCancel)
        {
            try { cts.Cancel(); } catch { }
        }
        var changed = false;
        foreach (var kv in _active.ToArray())
        {
            if (kv.Value.SyncKey == syncKey
                && !kv.Key.StartsWith("lan-serve:", StringComparison.Ordinal)
                && kv.Value.State is "running" or "pending")
            {
                if (_active.TryRemove(kv.Key, out _)) changed = true;
            }
        }
        if (changed) _onTransferStateChanged?.Invoke();
    }

    /// <summary>按 64 KiB 分段读取网络流并即时回调已读字节数，让进度条与 MB/s 速率平滑实时刷新。</summary>
    public static async Task<byte[]> ReadStreamWithProgressAsync(
        Stream stream, int expectedLength, Action<int>? onDelta, CancellationToken ct)
    {
        var initCap = expectedLength is > 0 and <= 16 * 1024 * 1024 ? expectedLength : 65536;
        using var ms = new MemoryStream(initCap);
        var buf = new byte[65536];
        while (true)
        {
            var n = await stream.ReadAsync(buf.AsMemory(0, buf.Length), ct);
            if (n <= 0) break;
            ms.Write(buf, 0, n);
            onDelta?.Invoke(n);
        }
        return ms.ToArray();
    }

    /// 对端开始拉取分块时调用：仅当 chunk 0 已被服务过或空闲超 1s（真正重头重下）才重置，避免 4 路并发乱序到达把进度清零。
    public void BeginLanChunkServe(SyncItemBlobRecord blob, int chunkIndex)
    {
        if (blob.Optional) return;
        lock (_lanServeLock)
        {
            if (_lanServeTrackers.TryGetValue(blob.SyncKey, out var existing))
            {
                var isGenuineRestart = chunkIndex == 0
                    && (existing.StartedChunks.Contains(0) || existing.Watch.ElapsedMilliseconds - existing.LastActivityMs >= 1000);
                if (isGenuineRestart)
                {
                    existing.CleanupCts?.Cancel();
                    existing.CleanupCts?.Dispose();
                    var fresh = new LanServeTracker();
                    fresh.StartedChunks.Add(chunkIndex);
                    _lanServeTrackers[blob.SyncKey] = fresh;
                }
                else
                {
                    existing.StartedChunks.Add(chunkIndex);
                    existing.LastActivityMs = existing.Watch.ElapsedMilliseconds;
                }
            }
            else
            {
                var fresh = new LanServeTracker();
                fresh.StartedChunks.Add(chunkIndex);
                _lanServeTrackers[blob.SyncKey] = fresh;
            }
        }
    }

    /// LAN 服务端流式推进发送进度（单层 120ms 节流 + 0.5s 滑动窗口实时测速，每文件仅启动 1 个看门狗循环）。
    public void RecordLanBytesWritten(SyncItemBlobRecord blob, int chunkIndex, long plainDelta, bool chunkFinished)
    {
        if (blob.Optional) return;
        var transferId = $"lan-serve:{blob.BlobId}";
        int doneCount;
        long servedBytes;
        long bps = 0;
        bool shouldPublish;
        CancellationTokenSource? startWatchdogCts = null;
        LanServeTracker tracker;
        lock (_lanServeLock)
        {
            if (!_lanServeTrackers.TryGetValue(blob.SyncKey, out tracker!))
            {
                tracker = new LanServeTracker();
                tracker.StartedChunks.Add(chunkIndex);
                _lanServeTrackers[blob.SyncKey] = tracker;
            }
            if (plainDelta > 0)
                tracker.ServedBytes = Math.Min(blob.PlaintextBytes, tracker.ServedBytes + plainDelta);
            if (chunkFinished)
                tracker.ServedChunks.Add(chunkIndex);
            doneCount = tracker.ServedChunks.Count;
            servedBytes = tracker.ServedBytes;
            var nowMs = tracker.Watch.ElapsedMilliseconds;
            var isDone = doneCount >= blob.ChunkCount || servedBytes >= blob.PlaintextBytes;
            tracker.LastActivityMs = nowMs;
            tracker.IdleTimeoutMs = isDone ? 1200 : 4000;
            shouldPublish = isDone || nowMs - tracker.LastPublishMs >= 120;
            if (shouldPublish)
            {
                tracker.LastPublishMs = nowMs;
                bps = tracker.Speed.Sample(nowMs, servedBytes);
            }
            if (!tracker.WatchdogRunning)
            {
                tracker.WatchdogRunning = true;
                startWatchdogCts = new CancellationTokenSource();
                tracker.CleanupCts = startWatchdogCts;
            }
        }
        if (shouldPublish)
        {
            Publish(new LiveTransferState(
                transferId, blob.SyncKey, blob.BlobId, "upload", "lan", "running",
                blob.PlaintextBytes, doneCount, blob.ChunkCount, BytesPerSecond: bps, DoneBytes: servedBytes));
        }
        if (startWatchdogCts is not null)
        {
            var token = startWatchdogCts.Token;
            var capturedTracker = tracker;
            _ = Task.Run(async () =>
            {
                try
                {
                    while (!token.IsCancellationRequested)
                    {
                        int waitMs;
                        lock (_lanServeLock)
                        {
                            if (!_lanServeTrackers.TryGetValue(blob.SyncKey, out var current) || !ReferenceEquals(current, capturedTracker))
                                return;
                            var elapsed = capturedTracker.Watch.ElapsedMilliseconds - capturedTracker.LastActivityMs;
                            waitMs = (int)(capturedTracker.IdleTimeoutMs - elapsed);
                        }
                        if (waitMs <= 0)
                        {
                            FinishLanServe(blob.SyncKey, transferId, blob.ChunkCount, blob.PlaintextBytes);
                            return;
                        }
                        await Task.Delay(Math.Max(100, waitMs), token);
                    }
                }
                catch (OperationCanceledException) { }
            }, CancellationToken.None);
        }
    }

    /// 收到对端 complete ACK 后立刻收起发送进度条，与对端亮绿标精确同步。
    public void CompleteLanServe(string syncKey)
    {
        lock (_lanServeLock)
        {
            if (_lanServeTrackers.Remove(syncKey, out var tracker))
            {
                tracker.CleanupCts?.Cancel();
                tracker.CleanupCts?.Dispose();
            }
        }
        foreach (var kv in _active.ToArray())
        {
            if (kv.Key.StartsWith("lan-serve:", StringComparison.Ordinal) && kv.Value.SyncKey == syncKey && kv.Value.State == "running")
            {
                Publish(kv.Value with { State = "completed", DoneChunks = kv.Value.TotalChunks, DoneBytes = kv.Value.PlaintextBytes, BytesPerSecond = 0 });
            }
        }
    }

    private void FinishLanServe(string syncKey, string transferId, int chunkCount, long plaintextBytes)
    {
        lock (_lanServeLock) _lanServeTrackers.Remove(syncKey);
        if (_active.TryGetValue(transferId, out var cur) && cur.State == "running")
            Publish(cur with { State = "completed", DoneChunks = chunkCount, DoneBytes = plaintextBytes, BytesPerSecond = 0 });
    }

    public async Task<SyncItemBlobRecord> IndexLocalFileAsync(
        string syncKey, string filePath, string role, bool optional, bool isZip, string? fileName, DerivedKeys keys, CancellationToken ct)
    {
        if (!File.Exists(filePath)) throw new FileNotFoundException("local_blob_missing", filePath);
        var totalBytes = new FileInfo(filePath).Length;
        var chunkSize = ProtocolV3Constants.BlobChunkBytes;
        var chunkCount = totalBytes == 0 ? 1 : (int)((totalBytes - 1) / chunkSize + 1);
        var chunkHashes = new List<string>(chunkCount);

        using var fullHash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        await using (var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 128 * 1024, FileOptions.Asynchronous | FileOptions.SequentialScan))
        {
            var buf = new byte[128 * 1024];
            for (var idx = 0; idx < chunkCount; idx++)
            {
                var expected = (int)Math.Max(0, Math.Min(chunkSize, totalBytes - (long)idx * chunkSize));
                using var chunkHash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
                var rem = expected;
                while (rem > 0)
                {
                    var n = await fs.ReadAsync(buf.AsMemory(0, Math.Min(buf.Length, rem)), ct);
                    if (n == 0) break;
                    fullHash.AppendData(buf, 0, n);
                    chunkHash.AppendData(buf, 0, n);
                    rem -= n;
                }
                chunkHashes.Add(Convert.ToHexStringLower(chunkHash.GetHashAndReset()));
            }
        }

        var plainSha = Convert.ToHexStringLower(fullHash.GetHashAndReset());
        var blobId = SyncCrypto.BlobId(keys.BlobIdKey, plainSha);
        return new SyncItemBlobRecord(
            syncKey, blobId, role, optional, plainSha, JsonSerializer.Serialize(chunkHashes),
            totalBytes, 0, chunkSize, chunkCount, isZip, fileName ?? Path.GetFileName(filePath),
            filePath, false, true, Rfc3339Milliseconds.Now());
    }

    public (byte[] Ciphertext, string Sha256) SealChunkZeroCopy(
        SyncItemBlobRecord blob, int chunkIndex, string spaceId, long keyEpoch, DerivedKeys keys)
    {
        if (chunkIndex < 0 || chunkIndex >= blob.ChunkCount) throw new ArgumentOutOfRangeException(nameof(chunkIndex));
        if (string.IsNullOrWhiteSpace(blob.LocalPath) || !File.Exists(blob.LocalPath))
            throw new FileNotFoundException("blob_source_missing");

        var offset = (long)chunkIndex * blob.ChunkSize;
        var length = (int)Math.Max(0, Math.Min(blob.ChunkSize, blob.PlaintextBytes - offset));
        var plain = new byte[length];
        if (length > 0)
        {
            using var fs = new FileStream(blob.LocalPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
            fs.Seek(offset, SeekOrigin.Begin);
            fs.ReadExactly(plain);
        }

        // 块级明文 SHA-256 防毒丸复核
        try
        {
            var hashes = JsonSerializer.Deserialize<string[]>(blob.ChunkHashesJson);
            if (hashes is not null && chunkIndex < hashes.Length && hashes[chunkIndex].Length == 64
                && SyncCrypto.Sha256Hex(plain) != hashes[chunkIndex])
            {
                throw new InvalidDataException("blob_source_changed");
            }
        }
        catch (JsonException) { }

        var allowZstd = !blob.IsZip && blob.Role == "file";
        var (prepared, flags) = allowZstd
            ? SyncCrypto.PrepareCompressiblePayload(plain, blob.FileName, false)
            : (plain, (byte)0);

        var nonce = SyncCrypto.DeterministicChunkNonce(keys.EncKey, blob.BlobId, spaceId, keyEpoch, chunkIndex, blob.ChunkCount);
        var aad = SyncCrypto.BlobAadBytes(spaceId, keyEpoch, blob.BlobId, chunkIndex, blob.ChunkCount, flags);
        var envelope = SyncCrypto.SealEnvelope(prepared, keys.EncKey, aad, flags, nonce);
        return (envelope, SyncCrypto.Sha256Hex(envelope));
    }

    private sealed class TransferProgressTracker(
        BlobTransferRuntime owner, string transferId, SyncItemBlobRecord blob,
        string direction, string sourceKind, long initialBytes, bool emitUpdates)
    {
        private readonly HashSet<int> _done = [];
        private readonly object _gate = new();
        private readonly Stopwatch _watch = Stopwatch.StartNew();
        private readonly SlidingSpeedMeter _speed = new();
        private long _transferredRun;
        private long _lastPublishMs = -1000;

        public int DoneCount { get { lock (_gate) return _done.Count; } }

        public void SeedDone(IEnumerable<int> indices)
        {
            lock (_gate)
            {
                foreach (var idx in indices) _done.Add(idx);
            }
        }

        public bool IsDone(int idx) { lock (_gate) return _done.Contains(idx); }

        public void PublishStart()
        {
            if (emitUpdates)
                owner.Publish(new LiveTransferState(transferId, blob.SyncKey, blob.BlobId, direction, sourceKind, "running", blob.PlaintextBytes, DoneCount, blob.ChunkCount, DoneBytes: initialBytes));
        }

        public void ReportBytes(int delta)
        {
            var runBytes = Interlocked.Add(ref _transferredRun, delta);
            if (!emitUpdates) return;
            var nowMs = _watch.ElapsedMilliseconds;
            var prevMs = Interlocked.Read(ref _lastPublishMs);
            if (nowMs - prevMs >= 120 && Interlocked.CompareExchange(ref _lastPublishMs, nowMs, prevMs) == prevMs)
            {
                long bps;
                int doneCount;
                lock (_gate) { bps = _speed.Sample(nowMs, runBytes); doneCount = _done.Count; }
                owner.Publish(new LiveTransferState(transferId, blob.SyncKey, blob.BlobId, direction, sourceKind, "running", blob.PlaintextBytes, doneCount, blob.ChunkCount, BytesPerSecond: bps, DoneBytes: Math.Min(blob.PlaintextBytes, initialBytes + runBytes)));
            }
        }

        public void MarkChunkDone(int idx)
        {
            int countDone;
            long bps;
            var nowMs = _watch.ElapsedMilliseconds;
            var curRun = Interlocked.Read(ref _transferredRun);
            var shouldEmit = false;
            lock (_gate)
            {
                _done.Add(idx);
                countDone = _done.Count;
                if (emitUpdates && (countDone >= blob.ChunkCount || nowMs - Interlocked.Read(ref _lastPublishMs) >= 120))
                {
                    Interlocked.Exchange(ref _lastPublishMs, nowMs);
                    bps = _speed.Sample(nowMs, curRun);
                    shouldEmit = true;
                }
                else
                {
                    bps = 0;
                }
            }
            if (shouldEmit)
                owner.Publish(new LiveTransferState(transferId, blob.SyncKey, blob.BlobId, direction, sourceKind, "running", blob.PlaintextBytes, countDone, blob.ChunkCount, BytesPerSecond: bps, DoneBytes: Math.Min(blob.PlaintextBytes, initialBytes + curRun)));
        }

        public void PublishCompleted()
        {
            if (emitUpdates)
                owner.Publish(new LiveTransferState(transferId, blob.SyncKey, blob.BlobId, direction, sourceKind, "completed", blob.PlaintextBytes, blob.ChunkCount, blob.ChunkCount, DoneBytes: blob.PlaintextBytes));
        }

        public void PublishFailed(string message)
        {
            if (emitUpdates)
                owner.Publish(new LiveTransferState(transferId, blob.SyncKey, blob.BlobId, direction, sourceKind, "failed", blob.PlaintextBytes, DoneCount, blob.ChunkCount, message));
        }
    }

    private static async Task RunChunkWorkersAsync(int chunkCount, int maxConcurrency, Func<int, CancellationToken, Task> worker, CancellationToken ct)
    {
        using var sem = new SemaphoreSlim(maxConcurrency, maxConcurrency);
        var tasks = Enumerable.Range(0, chunkCount).Select(async idx =>
        {
            await sem.WaitAsync(ct);
            try
            {
                ct.ThrowIfCancellationRequested();
                await worker(idx, ct);
            }
            finally { sem.Release(); }
        });
        await Task.WhenAll(tasks);
    }

    private async Task MarkBlobLocalAvailableAsync(SyncItemBlobRecord blob, string publishedPath, CancellationToken ct)
    {
        if (blob.Optional)
            await _store.SetOptionalBlobLocalAvailableAsync(blob.BlobId, publishedPath, ct);
        else
            await _store.SetBlobLocalAvailableAsync(blob.SyncKey, blob.BlobId, publishedPath, ct);

        if (blob.Role == "source_icon" &&
            await _store.RefreshAppAccentsAsync([Path.GetFileNameWithoutExtension(publishedPath)], ct) > 0)
            _onTransferStateChanged?.Invoke();
    }

    private static bool IsTransientChunkError(Exception ex, CancellationToken ct)
    {
        if (ct.IsCancellationRequested) return false;
        if (ex is OperationCanceledException) return true; // HttpClient 单块超时（非外部主动取消）
        if (ex is IOException && ex is not FileNotFoundException && ex is not InvalidDataException) return true;
        if (ex is HttpRequestException hre)
        {
            if (hre.StatusCode is null) return true;
            var code = (int)hre.StatusCode.Value;
            return code is 408 or 409 or 429 or >= 500;
        }
        return false;
    }

    /// <summary>单块瞬时网络/5xx/409 conflict 最多重试 2 次（300ms / 600ms），按块高水位防重试重复记账。</summary>
    private static async Task<T> WithChunkRetryAsync<T>(
        Action<int> onDelta,
        Func<Action<int>, Task<T>> action,
        CancellationToken ct)
    {
        var highWater = 0;
        for (var attempt = 0; attempt < 3; attempt++)
        {
            ct.ThrowIfCancellationRequested();
            var attemptBytes = 0;
            try
            {
                return await action(n =>
                {
                    if (n <= 0) return;
                    attemptBytes += n;
                    if (attemptBytes > highWater)
                    {
                        var diff = attemptBytes - highWater;
                        highWater = attemptBytes;
                        onDelta(diff);
                    }
                });
            }
            catch (Exception ex) when (attempt < 2 && IsTransientChunkError(ex, ct))
            {
                await Task.Delay(300 * (attempt + 1), ct);
            }
        }
        throw new InvalidOperationException("unreachable");
    }

    public async Task<long> UploadBlobToHubAsync(SyncItemBlobRecord blob, string spaceId, long keyEpoch, DerivedKeys keys, HubClient hub, CancellationToken ct)
    {
        var transferId = $"upload:{blob.BlobId}";
        var linked = LinkTransferCts(blob.SyncKey, ct);
        var token = linked.Token;
        TransferProgressTracker? tracker = null;
        try
        {
            var (alreadyComplete, uploadedSet) = await hub.HeadBlobAsync(blob.BlobId, blob.ChunkCount, token);
            if (alreadyComplete)
            {
                await _store.SetBlobCloudAvailableAsync(blob.BlobId, true, token);
                return 0;
            }

            var initialBytes = Math.Min(blob.PlaintextBytes, (long)uploadedSet.Count * blob.ChunkSize);
            tracker = new TransferProgressTracker(this, transferId, blob, "upload", "hub", initialBytes, emitUpdates: true);
            tracker.SeedDone(uploadedSet);
            tracker.PublishStart();

            var manifests = new BlobChunkManifest[blob.ChunkCount];
            await RunChunkWorkersAsync(blob.ChunkCount, maxConcurrency: 4, async (idx, workerCt) =>
            {
                var (cipher, sha) = SealChunkZeroCopy(blob, idx, spaceId, keyEpoch, keys);
                manifests[idx] = new BlobChunkManifest(idx, cipher.Length, sha);
                if (!tracker.IsDone(idx))
                {
                    await WithChunkRetryAsync(tracker.ReportBytes, async reportDelta =>
                    {
                        await hub.PutBlobChunkAsync(blob.BlobId, idx, blob.ChunkCount, cipher, sha, reportDelta, workerCt);
                        return true;
                    }, workerCt);
                    tracker.MarkChunkDone(idx);
                }
            }, token);

            var bumpedSeq = await hub.CompleteBlobAsync(blob.BlobId, manifests, manifests.Sum(m => (long)m.Length), token);
            await _store.SetBlobCloudAvailableAsync(blob.BlobId, true, token);
            tracker.PublishCompleted();
            return bumpedSeq;
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            RemoveTransfer(transferId);
            throw;
        }
        catch (Exception ex)
        {
            if (tracker is not null) tracker.PublishFailed(ex.Message);
            else Publish(new LiveTransferState(transferId, blob.SyncKey, blob.BlobId, "upload", "hub", "failed", blob.PlaintextBytes, 0, blob.ChunkCount, ex.Message));
            throw;
        }
        finally
        {
            UnlinkTransferCts(blob.SyncKey, linked);
        }
    }

    public async Task<BlobDownloadResult> DownloadBlobAsync(
        SyncItemBlobRecord blob, string spaceId, long keyEpoch, DerivedKeys keys, string sourceKind,
        Func<int, Action<int>, CancellationToken, Task<DownloadedBlobChunk>> fetchChunk,
        CancellationToken ct,
        string? externalDestination = null)
    {
        var transferId = $"download:{blob.BlobId}";
        var linked = LinkTransferCts(blob.SyncKey, ct);
        var token = linked.Token;
        var tracker = new TransferProgressTracker(this, transferId, blob, "download", sourceKind, 0, emitUpdates: !blob.Optional);
        tracker.PublishStart();

        // 外置下载在目标同卷暂存，零占用应用内部 downloads/received 目录与配额
        var isExternal = !string.IsNullOrWhiteSpace(externalDestination) && blob.Role == "file";
        var stagingDir = isExternal
            ? (blob.IsZip ? externalDestination! : Path.GetDirectoryName(externalDestination!)!)
            : Path.Combine(_dataRoot, "downloads");
        Directory.CreateDirectory(stagingDir);
        var tempFile = Path.Combine(stagingDir, $".purepaste-dl-{blob.BlobId[..Math.Min(12, blob.BlobId.Length)]}-{Guid.NewGuid():N}.part");

        try
        {
            using var fullHash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
            var pendingChunks = new SortedDictionary<int, byte[]>();
            var nextWriteIdx = 0;
            long writtenTotal = 0;

            await using (var fs = new FileStream(tempFile, FileMode.Create, FileAccess.Write, FileShare.None, 128 * 1024, FileOptions.SequentialScan))
            {
                var writeLock = new object();
                await RunChunkWorkersAsync(blob.ChunkCount, maxConcurrency: 4, async (idx, workerCt) =>
                {
                    var expectedPlainLen = (int)Math.Max(0, Math.Min(blob.ChunkSize, blob.PlaintextBytes - (long)idx * blob.ChunkSize));
                    var chunk = await WithChunkRetryAsync(tracker.ReportBytes, reportDelta => fetchChunk(idx, reportDelta, workerCt), workerCt);
                    if (chunk.Bytes.Length != chunk.DeclaredLength) throw new InvalidDataException("chunk_length_mismatch");
                    if (chunk.DeclaredSha256.Length == 64 && SyncCrypto.Sha256Hex(chunk.Bytes) != chunk.DeclaredSha256)
                        throw new InvalidDataException("chunk_sha256_mismatch");
                    var (plain, flags) = SyncCrypto.OpenEnvelope(
                        chunk.Bytes, keys.EncKey,
                        f => SyncCrypto.BlobAadBytes(spaceId, keyEpoch, blob.BlobId, idx, blob.ChunkCount, f),
                        expectedPlainLen + 64);
                    if (blob.IsZip && flags != 0) throw new InvalidDataException("zip_outer_must_not_be_zstd");
                    if (plain.Length != expectedPlainLen) throw new InvalidDataException("chunk_plaintext_length_mismatch");
                    // 严格按块序 0,1,2... 顺序落盘并边写边算整文件 SHA-256，省去结尾整文件二次全盘重读
                    lock (writeLock)
                    {
                        pendingChunks[idx] = plain;
                        while (pendingChunks.TryGetValue(nextWriteIdx, out var ordered))
                        {
                            pendingChunks.Remove(nextWriteIdx);
                            fs.Write(ordered, 0, ordered.Length);
                            fullHash.AppendData(ordered);
                            writtenTotal += ordered.Length;
                            nextWriteIdx++;
                        }
                    }
                    tracker.MarkChunkDone(idx);
                }, token);
                await fs.FlushAsync(token);
            }

            if (writtenTotal != blob.PlaintextBytes || pendingChunks.Count != 0)
                throw new InvalidDataException("blob_size_mismatch");
            var actualSha = Convert.ToHexStringLower(fullHash.GetHashAndReset());
            if (actualSha != blob.PlaintextSha256.ToLowerInvariant()) throw new InvalidDataException("blob_sha256_mismatch");
            if (SyncCrypto.BlobId(keys.BlobIdKey, actualSha) != blob.BlobId) throw new InvalidDataException("blob_id_mismatch");

            if (isExternal)
            {
                if (blob.IsZip)
                {
                    var stageDir = Path.Combine(externalDestination!, $".purepaste-extract-{Guid.NewGuid():N}");
                    Directory.CreateDirectory(stageDir);
                    var movedPaths = new List<string>();
                    try
                    {
                        ExtractSafeZip(tempFile, stageDir);
                        foreach (var entry in Directory.GetFileSystemEntries(stageDir).OrderBy(Path.GetFileName, StringComparer.OrdinalIgnoreCase))
                        {
                            var name = Path.GetFileName(entry);
                            var target = UniqueDestinationPath(externalDestination!, name);
                            if (Directory.Exists(entry)) Directory.Move(entry, target);
                            else File.Move(entry, target);
                            movedPaths.Add(target);
                        }
                    }
                    finally
                    {
                        try { if (Directory.Exists(stageDir)) Directory.Delete(stageDir, true); } catch { }
                        try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch { }
                    }
                    await _store.SetBlobExternalReadyAsync(blob.SyncKey, blob.BlobId, externalDestination!, localAvailable: false, token);
                    tracker.PublishCompleted();
                    return new BlobDownloadResult(externalDestination!, movedPaths.Count > 0 ? movedPaths.ToArray() : [externalDestination!]);
                }
                else
                {
                    File.Move(tempFile, externalDestination!, true);
                    await _store.SetBlobExternalReadyAsync(blob.SyncKey, blob.BlobId, externalDestination!, localAvailable: true, token);
                    tracker.PublishCompleted();
                    return new BlobDownloadResult(externalDestination!, [externalDestination!]);
                }
            }

            var published = PublishVerifiedBlob(blob, tempFile, actualSha);
            await MarkBlobLocalAvailableAsync(blob, published, token);
            tracker.PublishCompleted();
            return new BlobDownloadResult(published);
        }
        catch (OperationCanceledException) when (token.IsCancellationRequested)
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch { }
            if (!blob.Optional) RemoveTransfer(transferId);
            throw;
        }
        catch (Exception ex)
        {
            try { if (File.Exists(tempFile)) File.Delete(tempFile); } catch { }
            tracker.PublishFailed(ex.Message);
            throw;
        }
        finally
        {
            UnlinkTransferCts(blob.SyncKey, linked);
        }
    }

    public async Task<string> IngestSidecarBlobAsync(
        SyncItemBlobRecord blob, byte[] ciphertext, string spaceId, long keyEpoch, DerivedKeys keys, CancellationToken ct)
    {
        var (plain, _) = SyncCrypto.OpenEnvelope(
            ciphertext, keys.EncKey,
            f => SyncCrypto.BlobAadBytes(spaceId, keyEpoch, blob.BlobId, 0, 1, f),
            (int)Math.Max(64, blob.PlaintextBytes + 64));
        var actualSha = SyncCrypto.Sha256Hex(plain);
        if (actualSha != blob.PlaintextSha256.ToLowerInvariant()) throw new InvalidDataException("sidecar_sha256_mismatch");

        var stagingDir = Path.Combine(_dataRoot, "downloads");
        Directory.CreateDirectory(stagingDir);
        var tempFile = Path.Combine(stagingDir, $".sidecar-{blob.BlobId[..12]}.tmp");
        await File.WriteAllBytesAsync(tempFile, plain, ct);
        var published = PublishVerifiedBlob(blob, tempFile, actualSha);
        await MarkBlobLocalAvailableAsync(blob, published, ct);
        return published;
    }

    private static string UniqueDestinationPath(string dir, string name)
    {
        var candidate = Path.Combine(dir, name);
        if (!File.Exists(candidate) && !Directory.Exists(candidate)) return candidate;
        var stem = Path.GetFileNameWithoutExtension(name);
        var ext = Path.GetExtension(name);
        for (var i = 1; i <= 999; i++)
        {
            var next = Path.Combine(dir, $"{stem} ({i}){ext}");
            if (!File.Exists(next) && !Directory.Exists(next)) return next;
        }
        return Path.Combine(dir, $"{stem}-{Guid.NewGuid():N[..6]}{ext}");
    }

    /// <summary>返回多文件 ZIP 归档对应的同级解包目录（sync_item_blobs.local_path 恒指向 archive.zip 常规文件）。</summary>
    public static string ExtractedDirForZipBlob(string zipPath) =>
        Path.Combine(Path.GetDirectoryName(zipPath)!, "extracted");

    private string PublishVerifiedBlob(SyncItemBlobRecord blob, string tempFile, string actualSha)
    {
        if (blob.Role == "source_icon")
        {
            var dir = Path.Combine(_dataRoot, "app-icons");
            Directory.CreateDirectory(dir);
            var dst = Path.Combine(dir, actualSha + ".png");
            File.Move(tempFile, dst, true);
            SourceIconFiles.NotifyPublished(dst);
            return dst;
        }
        if (blob.Role == "image")
        {
            var dir = Path.Combine(_dataRoot, "content");
            Directory.CreateDirectory(dir);
            var dst = Path.Combine(dir, blob.SyncKey + ".png");
            File.Move(tempFile, dst, true);
            return dst;
        }
        var recvDir = Path.Combine(_dataRoot, "received", blob.SyncKey);
        Directory.CreateDirectory(recvDir);
        if (blob.IsZip)
        {
            var zipDst = Path.Combine(recvDir, "archive.zip");
            File.Move(tempFile, zipDst, true);
            var extractDir = Path.Combine(recvDir, "extracted");
            var tempExtractDir = Path.Combine(recvDir, $".extracted-{Guid.NewGuid():N}");
            var backupDir = Path.Combine(recvDir, $".extracted-old-{Guid.NewGuid():N}");
            Directory.CreateDirectory(tempExtractDir);
            try
            {
                // 先在临时目录完成安全解压与 Zip Bomb 校验，再原子替换 extracted/
                ExtractSafeZip(zipDst, tempExtractDir);
                var movedOld = false;
                if (Directory.Exists(extractDir))
                {
                    Directory.Move(extractDir, backupDir);
                    movedOld = true;
                }
                try
                {
                    Directory.Move(tempExtractDir, extractDir);
                }
                catch
                {
                    if (movedOld && Directory.Exists(backupDir) && !Directory.Exists(extractDir))
                    {
                        try { Directory.Move(backupDir, extractDir); } catch { }
                    }
                    throw;
                }
                if (movedOld && Directory.Exists(backupDir))
                {
                    try { Directory.Delete(backupDir, true); } catch { }
                }
            }
            catch
            {
                try { if (Directory.Exists(tempExtractDir)) Directory.Delete(tempExtractDir, true); } catch { }
                throw;
            }
            // 严禁删除 archive.zip：local_path 恒指向 archive.zip，确保二次上传 Hub 或 LAN 零副本分发有效
            return zipDst;
        }
        var safeName = string.Concat((blob.FileName ?? $"file-{blob.BlobId[..8]}").Select(c => Path.GetInvalidFileNameChars().Contains(c) ? '_' : c));
        if (safeName.Length > 120) safeName = safeName[..120];
        var fileDst = Path.Combine(recvDir, safeName);
        File.Move(tempFile, fileDst, true);
        return fileDst;
    }

    private static void ExtractSafeZip(string zipPath, string destinationRoot)
    {
        const int maxEntries = 10_000;
        const long maxEntryBytes = 4L * 1024 * 1024 * 1024;
        const long maxTotalBytes = 20L * 1024 * 1024 * 1024;
        const double maxCompressionRatio = 1000.0;

        var fullRoot = Path.GetFullPath(destinationRoot);
        if (!fullRoot.EndsWith(Path.DirectorySeparatorChar)) fullRoot += Path.DirectorySeparatorChar;

        using var archive = ZipFile.OpenRead(zipPath);
        if (archive.Entries.Count > maxEntries)
            throw new InvalidDataException("zip_too_many_entries");

        var seenFiles = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        long totalWritten = 0;
        var buffer = new byte[64 * 1024];

        foreach (var entry in archive.Entries)
        {
            if (entry.FullName.Contains('\0') || entry.FullName.StartsWith('/') || entry.FullName.StartsWith('\\')
                || Path.IsPathRooted(entry.FullName))
            {
                throw new InvalidDataException("zip_slip_detected");
            }
            // 拒绝符号链接条目（Unix mode 0120000）
            var unixMode = (entry.ExternalAttributes >> 16) & 0xF000;
            if (unixMode == 0xA000)
                throw new InvalidDataException("zip_symlink_rejected");

            var target = Path.GetFullPath(Path.Combine(destinationRoot, entry.FullName));
            if (!target.StartsWith(fullRoot, StringComparison.OrdinalIgnoreCase))
                throw new InvalidDataException("zip_slip_detected");

            if (string.IsNullOrEmpty(entry.Name))
            {
                Directory.CreateDirectory(target);
                continue;
            }

            if (!seenFiles.Add(target))
                throw new InvalidDataException("zip_duplicate_entry");
            if (entry.Length > maxEntryBytes)
                throw new InvalidDataException("zip_entry_too_large");
            if (entry.CompressedLength > 0 && entry.Length > 1024 * 1024
                && (double)entry.Length / entry.CompressedLength > maxCompressionRatio)
            {
                throw new InvalidDataException("zip_bomb_ratio_exceeded");
            }

            Directory.CreateDirectory(Path.GetDirectoryName(target)!);
            using var src = entry.Open();
            using var dst = new FileStream(target, FileMode.Create, FileAccess.Write, FileShare.None, 64 * 1024);
            long entryWritten = 0;
            int read;
            while ((read = src.Read(buffer, 0, buffer.Length)) > 0)
            {
                entryWritten += read;
                totalWritten += read;
                if (entryWritten > maxEntryBytes)
                    throw new InvalidDataException("zip_entry_too_large");
                if (totalWritten > maxTotalBytes)
                    throw new InvalidDataException("zip_total_too_large");
                if (entryWritten > 1024 * 1024 && entry.CompressedLength > 0
                    && (double)entryWritten / entry.CompressedLength > maxCompressionRatio)
                {
                    throw new InvalidDataException("zip_bomb_ratio_exceeded");
                }
                dst.Write(buffer, 0, read);
            }
        }
    }
}
