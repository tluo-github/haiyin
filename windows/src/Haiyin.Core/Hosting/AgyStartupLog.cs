using System.Text.RegularExpressions;

namespace Haiyin.Core.Hosting;

/// <summary>
/// agy 只在收到首条消息、建好会话后才触发 SessionStart，启动时没有 hook 可等。
/// 所以和 Mac 端一样按进程号找它自己的启动日志（<c>~/.gemini/antigravity-cli/log/cli-*.log</c>），出现登录完成标记才算就绪。只读，不碰终端屏幕。
/// </summary>
public static class AgyStartupLog
{
    public const string ReadyMarker = "Experiments refreshed after login";

    public static string DirectoryFor(string userProfile) => Path.Combine(userProfile, ".gemini", "antigravity-cli", "log");

    public static bool IsReady(string logDirectory, int processId, DateTime startedUtc)
    {
        if (!Directory.Exists(logDirectory))
        {
            return false;
        }
        try
        {
            foreach (var file in new DirectoryInfo(logDirectory).EnumerateFiles("cli-*.log")
                         .Where(f => f.CreationTimeUtc >= startedUtc.AddSeconds(-5) || f.LastWriteTimeUtc >= startedUtc.AddSeconds(-5))
                         .OrderByDescending(f => f.CreationTimeUtc))
            {
                using var stream = new FileStream(file.FullName, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
                using var reader = new StreamReader(stream);
                if (IsReadyLog(reader.ReadToEnd(), processId))
                {
                    return true;
                }
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // 正在写或被清理，下次轮询再看
        }
        return false;
    }

    internal static bool IsReadyLog(string text, int processId) =>
        Regex.IsMatch(text, $@"process with pid {processId}\b") && text.Contains(ReadyMarker, StringComparison.Ordinal);
}
