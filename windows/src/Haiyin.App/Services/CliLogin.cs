using System.Text;
using Haiyin.Core.Pty;

namespace Haiyin.App.Services;

/// <summary>在后台伪终端里跑官方 CLI 的登录命令：它自己打开浏览器完成登录，海印只转述输出、不碰凭据。</summary>
internal static class CliLogin
{
    private static readonly TimeSpan Limit = TimeSpan.FromMinutes(10);

    /// <summary>命令自己结束返回 true；超时或取消时结束它并返回 false。<paramref name="onLine"/> 在后台线程调用。</summary>
    public static async Task<bool> RunAsync(string file, IReadOnlyList<string> arguments, string workingDirectory,
        IReadOnlyDictionary<string, string?>? environment, Action<string> onLine, CancellationToken cancel = default)
    {
        using var pty = ConPtySession.Start(new ConPtyStartInfo
        {
            FileName = file,
            Arguments = arguments,
            WorkingDirectory = workingDirectory,
            Environment = environment ?? new Dictionary<string, string?>(),
        });
        var decoder = Encoding.UTF8.GetDecoder();
        var pending = new StringBuilder();
        pty.OutputReceived += (_, chunk) =>
        {
            lock (pending)
            {
                var chars = new char[decoder.GetCharCount(chunk.Span, flush: false)];
                decoder.GetChars(chunk.Span, chars, flush: false);
                pending.Append(chars);
                var text = pending.ToString();
                var cut = text.LastIndexOfAny(['\n', '\r']);
                if (cut < 0)
                {
                    return;
                }
                pending.Remove(0, cut + 1);
                foreach (var line in Ansi.Strip(text[..cut]).Split('\n').Select(l => l.Trim()).Where(l => l.Length > 0))
                {
                    onLine(line);
                }
            }
        };
        var completed = await Task.WhenAny(pty.Exited, Task.Delay(Limit, cancel));
        return completed == pty.Exited;
    }
}
