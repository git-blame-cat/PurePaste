using System.Security.Cryptography;

namespace PurePaste.Storage;

public static class Uuid7
{
    public static bool IsValid(string value)=>value.Length==36&&value[14]=='7'&&Guid.TryParseExact(value,"D",out _);
    public static string NewString()
    {
        Span<byte> bytes = stackalloc byte[16];
        RandomNumberGenerator.Fill(bytes);
        var milliseconds = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
        bytes[0] = (byte)(milliseconds >> 40); bytes[1] = (byte)(milliseconds >> 32);
        bytes[2] = (byte)(milliseconds >> 24); bytes[3] = (byte)(milliseconds >> 16);
        bytes[4] = (byte)(milliseconds >> 8); bytes[5] = (byte)milliseconds;
        bytes[6] = (byte)((bytes[6] & 0x0f) | 0x70);
        bytes[8] = (byte)((bytes[8] & 0x3f) | 0x80);
        // Guid(byte[]) 对前三段使用小端；先换成 RFC 4122 的 .NET 构造顺序。
        (bytes[0], bytes[3]) = (bytes[3], bytes[0]); (bytes[1], bytes[2]) = (bytes[2], bytes[1]);
        (bytes[4], bytes[5]) = (bytes[5], bytes[4]); (bytes[6], bytes[7]) = (bytes[7], bytes[6]);
        return new Guid(bytes).ToString("D");
    }
}
