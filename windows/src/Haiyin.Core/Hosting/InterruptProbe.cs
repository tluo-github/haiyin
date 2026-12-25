using System.Text;

namespace Haiyin.Core.Hosting;

public enum InterruptOutcome
{
    /// <summary>打断后会话文件里还没有新动静。</summary>
    Unknown,
    /// <summary>有新的 AI 输出，但没有打断标记。</summary>
    Output,
    /// <summary>出现了打断标记。</summary>
    Interrupted,
}

/// <summary>
/// 确认「打断」已生效：Claude Code 被 Esc 打断时不触发任何 hook，只在会话文件里追加一条
/// <c>[Request interrupted by user]</c>。从打断前的文件末尾往后找这条标记（只读）。
/// </summary>
public sealed class InterruptProbe
{
    // 标记是某个 text / content 字段的开头；正文里引用它时引号会被转义成 \"，不会误中
    private static readonly byte[][] Markers =
    [
        Encoding.UTF8.GetBytes("\"text\":\"[Request interrupted by user"),
        Encoding.UTF8.GetBytes("\"content\":\"[Request interrupted by user"),
    ];

    private static readonly byte[] Assistant = Encoding.UTF8.GetBytes("\"type\":\"assistant\"");

    private readonly string _path;
    private readonly long _baseline;

    public InterruptProbe(string path)
    {
        _path = path ?? throw new ArgumentNullException(nameof(path));
        var file = new FileInfo(path);
        _baseline = file.Exists ? file.Length : 0;
    }

    public InterruptOutcome Check()
    {
        try
        {
            using var stream = new FileStream(_path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
            if (stream.Length <= _baseline)
            {
                return InterruptOutcome.Unknown;
            }
            stream.Seek(_baseline, SeekOrigin.Begin);
            using var added = new MemoryStream();
            stream.CopyTo(added);
            var bytes = added.GetBuffer().AsSpan(0, (int)added.Length);
            foreach (var marker in Markers)
            {
                if (bytes.IndexOf(marker) >= 0)
                {
                    return InterruptOutcome.Interrupted;
                }
            }
            return bytes.IndexOf(Assistant) >= 0 ? InterruptOutcome.Output : InterruptOutcome.Unknown;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return InterruptOutcome.Unknown;
        }
    }
}
