using System.Collections.Concurrent;
using System.Numerics;
using System.Security.Cryptography;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace PurePaste.Clipboard;

public sealed record ImageFingerprint(string HashHex, byte[] GraySamples);

public sealed class ClipboardLoopGuard
{
    private sealed record Candidate(DateTimeOffset ExpiresAt, string? TextHash, ImageFingerprint? Image);
    private readonly ConcurrentQueue<Candidate> _recent = new();
    private long _writeGeneration;
    private uint _lastWrittenSequence;

    public string NewMarker()
    {
        var generation = Interlocked.Increment(ref _writeGeneration);
        return $"pp2:{generation}:{DateTimeOffset.UtcNow.AddSeconds(5).ToUnixTimeMilliseconds()}";
    }

    public void CommitWrite(uint sequence, string? text, BitmapSource? image)
    {
        Volatile.Write(ref _lastWrittenSequence, sequence);
        RegisterAttributed(text, image);
    }

    public void RollbackWrite() => Volatile.Write(ref _lastWrittenSequence, 0);
    public bool IsOwnSequence(uint sequence) => sequence != 0 && sequence == Volatile.Read(ref _lastWrittenSequence);

    public static bool IsValidMarker(object? marker)
    {
        var parts = Convert.ToString(marker)?.Split(':');
        return parts is ["pp2", _, _] && long.TryParse(parts[2], out var expires) && expires >= DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
    }

    public void RegisterAttributed(string? text, BitmapSource? image)
    {
        _recent.Enqueue(new Candidate(DateTimeOffset.UtcNow.AddSeconds(5), text is null ? null : TextHash(text), image is null ? null : Fingerprint(image)));
        Prune();
    }

    public bool IsAttributedDuplicate(string? text, BitmapSource? image)
    {
        Prune();
        var textHash = text is null ? null : TextHash(text);
        var imageFingerprint = image is null ? null : Fingerprint(image);
        foreach (var candidate in _recent)
        {
            if (textHash is not null && candidate.TextHash is not null && CryptographicOperations.FixedTimeEquals(Convert.FromHexString(textHash), Convert.FromHexString(candidate.TextHash))) return true;
            if (imageFingerprint is not null && candidate.Image is not null && Similar(imageFingerprint, candidate.Image)) return true;
        }
        return false;
    }

    public static ImageFingerprint Fingerprint(BitmapSource image)
    {
        BitmapSource source = image;
        if (source.Format != PixelFormats.Gray8) { source = new FormatConvertedBitmap(source, PixelFormats.Gray8, null, 0); source.Freeze(); }
        var scaled = new TransformedBitmap(source, new ScaleTransform(17d / source.PixelWidth, 16d / source.PixelHeight)); scaled.Freeze();
        var gray = new byte[17 * 16]; scaled.CopyPixels(gray, 17, 0);
        var hash = new byte[32];
        for (var row = 0; row < 16; row++)
        for (var col = 0; col < 16; col++)
        {
            if (gray[row * 17 + col] > gray[row * 17 + col + 1]) hash[(row * 16 + col) / 8] |= (byte)(1 << (7 - col % 8));
        }
        return new ImageFingerprint(Convert.ToHexStringLower(hash), gray);
    }

    private static bool Similar(ImageFingerprint left, ImageFingerprint right)
    {
        var a = Convert.FromHexString(left.HashHex); var b = Convert.FromHexString(right.HashHex); var distance = 0;
        for (var i = 0; i < a.Length; i++) distance += BitOperations.PopCount((uint)(a[i] ^ b[i]));
        if (distance > 8 || left.GraySamples.Length != right.GraySamples.Length) return false;
        long difference = 0; for (var i = 0; i < left.GraySamples.Length; i++) difference += Math.Abs(left.GraySamples[i] - right.GraySamples[i]);
        return difference / (255d * left.GraySamples.Length) <= 0.02;
    }

    private static string TextHash(string text) => Convert.ToHexStringLower(SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(text)));
    private void Prune() { var now = DateTimeOffset.UtcNow; while (_recent.TryPeek(out var item) && item.ExpiresAt < now) _recent.TryDequeue(out _); }
}
