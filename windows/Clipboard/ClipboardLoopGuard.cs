using System.Collections.Concurrent;
using System.Numerics;
using System.Security.Cryptography;
using System.Text;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace PurePaste.Clipboard;

public sealed record ImageFingerprint(string HashHex, byte[] GraySamples);

public sealed class ClipboardLoopGuard
{
    private sealed record Candidate(
        DateTimeOffset ExpiresAt,
        string? TextHash,
        string? NormalizedTextHash,
        ImageFingerprint? Image,
        string? FilesHash,
        string? FilesSignature);

    private sealed record SequenceSlot(uint StartSequence, uint EndSequence, DateTimeOffset ExpiresAt);
    private readonly ConcurrentQueue<Candidate> _recent = new();
    private readonly ConcurrentDictionary<long, SequenceSlot> _ownSequences = new();
    private long _writeGeneration;

    public string NewMarker()
    {
        var generation = Interlocked.Increment(ref _writeGeneration);
        return $"pp2:{generation}:{DateTimeOffset.UtcNow.AddSeconds(5).ToUnixTimeMilliseconds()}";
    }

    /// <summary>写前采样系统剪贴板序列号，分配闭区间槽位令牌，覆盖多格式 SetDataObject 跳号。</summary>
    public long BeginWrite(uint preSequence)
    {
        var token = Interlocked.Increment(ref _writeGeneration);
        var start = preSequence == uint.MaxValue ? 1u : preSequence + 1u;
        _ownSequences[token] = new SequenceSlot(start, start, DateTimeOffset.UtcNow.AddSeconds(5));
        PruneSequences();
        return token;
    }

    public void CommitWrite(long token, uint postSequence, string? text, BitmapSource? image, string? filesHash = null, string? filesSignature = null)
    {
        if (postSequence != 0 && _ownSequences.TryGetValue(token, out var existing))
        {
            var start = existing.StartSequence;
            var end = postSequence >= start ? postSequence : start;
            _ownSequences[token] = new SequenceSlot(start, end, DateTimeOffset.UtcNow.AddSeconds(5));
        }
        else if (postSequence != 0)
        {
            _ownSequences[token] = new SequenceSlot(postSequence, postSequence, DateTimeOffset.UtcNow.AddSeconds(5));
        }
        else
        {
            _ownSequences.TryRemove(token, out _);
        }
        PruneSequences();
        RegisterAttributed(text, image, filesHash, filesSignature);
    }

    public void RollbackWrite(long token) => _ownSequences.TryRemove(token, out _);

    public bool IsOwnSequence(uint sequence)
    {
        if (sequence == 0) return false;
        PruneSequences();
        var now = DateTimeOffset.UtcNow;
        foreach (var slot in _ownSequences.Values)
        {
            if (sequence >= slot.StartSequence && sequence <= slot.EndSequence && slot.ExpiresAt >= now) return true;
        }
        return false;
    }

    private void PruneSequences()
    {
        var now = DateTimeOffset.UtcNow;
        foreach (var kv in _ownSequences)
        {
            if (kv.Value.ExpiresAt < now) _ownSequences.TryRemove(kv.Key, out _);
        }
        if (_ownSequences.Count > 32)
        {
            foreach (var key in _ownSequences.Keys.OrderBy(k => k).Take(_ownSequences.Count - 32))
                _ownSequences.TryRemove(key, out _);
        }
    }

    public static bool IsValidMarker(object? marker)
    {
        var parts = Convert.ToString(marker)?.Split(':');
        return parts is ["pp2", _, _]
            && long.TryParse(parts[2], out var expires)
            && expires >= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    }

    public void RegisterAttributed(string? text, BitmapSource? image, string? filesHash = null, string? filesSignature = null)
    {
        _recent.Enqueue(new Candidate(
            DateTimeOffset.UtcNow.AddSeconds(5),
            text is null ? null : TextHash(text),
            text is null ? null : TextHash(NormalizeNewlines(text)),
            image is null ? null : Fingerprint(image),
            string.IsNullOrWhiteSpace(filesHash) ? null : filesHash.ToLowerInvariant(),
            string.IsNullOrWhiteSpace(filesSignature) ? null : filesSignature));
        Prune();
    }

    public bool IsAttributedDuplicate(string? text, BitmapSource? image, DateTimeOffset? capturedAt = null)
    {
        Prune();
        var at = capturedAt ?? DateTimeOffset.UtcNow;
        var textHash = text is null ? null : TextHash(text);
        var normTextHash = text is null ? null : TextHash(NormalizeNewlines(text));
        var imageFingerprint = image is null ? null : Fingerprint(image);
        foreach (var candidate in _recent)
        {
            if (candidate.ExpiresAt < at) continue;
            if (textHash is not null && candidate.TextHash is not null
                && CryptographicOperations.FixedTimeEquals(
                    Convert.FromHexString(textHash),
                    Convert.FromHexString(candidate.TextHash)))
            {
                return true;
            }
            if (normTextHash is not null && candidate.NormalizedTextHash is not null
                && CryptographicOperations.FixedTimeEquals(
                    Convert.FromHexString(normTextHash),
                    Convert.FromHexString(candidate.NormalizedTextHash)))
            {
                return true;
            }
            if (imageFingerprint is not null && candidate.Image is not null
                && Similar(imageFingerprint, candidate.Image))
            {
                return true;
            }
        }
        return false;
    }

    public bool IsAttributedFilesDuplicate(string? contentHash, string? filesSignature, DateTimeOffset? capturedAt = null)
    {
        Prune();
        var at = capturedAt ?? DateTimeOffset.UtcNow;
        var lowerHash = string.IsNullOrWhiteSpace(contentHash) ? null : contentHash.ToLowerInvariant();
        foreach (var candidate in _recent)
        {
            if (candidate.ExpiresAt < at) continue;
            if (lowerHash is not null && candidate.FilesHash is not null
                && string.Equals(lowerHash, candidate.FilesHash, StringComparison.Ordinal))
            {
                return true;
            }
            if (!string.IsNullOrWhiteSpace(filesSignature) && !string.IsNullOrWhiteSpace(candidate.FilesSignature)
                && string.Equals(filesSignature, candidate.FilesSignature, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }
        return false;
    }

    public static ImageFingerprint Fingerprint(BitmapSource image)
    {
        // Resample safely to exact 17x16 pixels and pre-composite alpha onto white (255) to match macOS/Android.
        const int targetW = 17;
        const int targetH = 16;
        var bgra = image.Format == PixelFormats.Bgra32
            ? image
            : new FormatConvertedBitmap(image, PixelFormats.Bgra32, null, 0);
        if (bgra.CanFreeze && !bgra.IsFrozen) bgra.Freeze();

        var srcW = Math.Max(1, bgra.PixelWidth);
        var srcH = Math.Max(1, bgra.PixelHeight);
        var stride = srcW * 4;
        var pixels = new byte[stride * srcH];
        bgra.CopyPixels(pixels, stride, 0);

        var gray = new byte[targetW * targetH];
        for (var y = 0; y < targetH; y++)
        {
            var sy = Math.Min(srcH - 1, (int)((y + 0.5) * srcH / targetH));
            var rowOffset = sy * stride;
            for (var x = 0; x < targetW; x++)
            {
                var sx = Math.Min(srcW - 1, (int)((x + 0.5) * srcW / targetW));
                var p = rowOffset + sx * 4;
                var a = pixels[p + 3];
                var b = (pixels[p] * a + 255 * (255 - a)) / 255;
                var g = (pixels[p + 1] * a + 255 * (255 - a)) / 255;
                var r = (pixels[p + 2] * a + 255 * (255 - a)) / 255;
                gray[y * targetW + x] = (byte)Math.Clamp((int)Math.Round(0.299 * r + 0.587 * g + 0.114 * b), 0, 255);
            }
        }

        var hash = new byte[32];
        for (var row = 0; row < 16; row++)
        {
            for (var col = 0; col < 16; col++)
            {
                if (gray[row * 17 + col] > gray[row * 17 + col + 1])
                    hash[(row * 16 + col) / 8] |= (byte)(1 << (7 - col % 8));
            }
        }
        return new ImageFingerprint(Convert.ToHexStringLower(hash), gray);
    }

    private static bool Similar(ImageFingerprint left, ImageFingerprint right)
    {
        var a = Convert.FromHexString(left.HashHex);
        var b = Convert.FromHexString(right.HashHex);
        var distance = 0;
        for (var i = 0; i < a.Length; i++)
            distance += BitOperations.PopCount((uint)(a[i] ^ b[i]));
        if (distance > 8 || left.GraySamples.Length != right.GraySamples.Length)
            return false;

        long difference = 0;
        for (var i = 0; i < left.GraySamples.Length; i++)
            difference += Math.Abs(left.GraySamples[i] - right.GraySamples[i]);
        return difference / (255d * left.GraySamples.Length) <= 0.02;
    }

    private static string NormalizeNewlines(string text) => text.Replace("\r\n", "\n").Replace("\r", "\n");

    private static string TextHash(string text) =>
        Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(text)));

    // 保留 10s 处理宽限后再物理出队，实际比对严格按 candidate.ExpiresAt >= capturedAt 判定
    private void Prune()
    {
        var cutoff = DateTimeOffset.UtcNow.AddSeconds(-10);
        while (_recent.TryPeek(out var item) && item.ExpiresAt < cutoff)
            _recent.TryDequeue(out _);
    }
}
