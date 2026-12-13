using System.Globalization;
using System.IO;
using System.Text;

namespace PurePaste.Platform;

/// <summary>
/// 轻量线程安全本地诊断日志（落盘至 %LOCALAPPDATA%\PurePaste\logs\purepaste.log）：
/// - 单文件超 2 MiB 自动轮转至 purepaste.log.1，最多保留 2 份，零磁盘膨胀；
/// - 仅记录结构化状态、错误码与异常类型/消息，严禁写入剪贴板明文、密钥或令牌。
/// </summary>
public static class AppLog
{
    private const long MaxBytes = 2L * 1024 * 1024;
    private static readonly object Gate = new();
    private static string? _logPath;

    public static void Initialize(string dataRoot)
    {
        try
        {
            var dir = Path.Combine(dataRoot, "logs");
            Directory.CreateDirectory(dir);
            lock (Gate) _logPath = Path.Combine(dir, "purepaste.log");
        }
        catch { }
    }

    public static void Info(string category, string message) => Write("INFO", category, message);

    public static void Warn(string category, string message, Exception? ex = null) =>
        Write("WARN", category, ex is null ? message : $"{message} ({ex.GetType().Name}: {ex.Message})");

    private static void Write(string level, string category, string message)
    {
        var path = _logPath;
        if (string.IsNullOrEmpty(path)) return;
        var line = $"{DateTimeOffset.Now.ToString("yyyy-MM-dd HH:mm:ss.fff", CultureInfo.InvariantCulture)} [{level}] [{category}] {message}{Environment.NewLine}";
        lock (Gate)
        {
            try
            {
                if (File.Exists(path) && new FileInfo(path).Length >= MaxBytes)
                {
                    var backup = path + ".1";
                    File.Move(path, backup, overwrite: true);
                }
                File.AppendAllText(path, line, Encoding.UTF8);
            }
            catch { }
        }
    }
}
