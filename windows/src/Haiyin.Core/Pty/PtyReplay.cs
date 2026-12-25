using System.Text;
using System.Text.RegularExpressions;

namespace Haiyin.Core.Pty;

/// <summary>回放历史输出前的清理：历史里程序向终端发的「查询」不能再放一遍，否则新终端会回答，答案会变成键盘输入送进会话。</summary>
public static partial class PtyReplay
{
    // 设备属性、光标 / 状态报告、终端版本、模式查询、键盘协议查询、颜色查询、DCS 能力查询
    [GeneratedRegex(@"\x1b\[(?:[?>=]?[0-9;]*c|\??[0-9;]*n|>[0-9;]*q|\??[0-9;]*\$p|\?u)|\x1b\][0-9]+;(?:[0-9]+;)?\?(?:\x07|\x1b\\)|\x1bP[+$]q[^\x1b]*\x1b\\")]
    private static partial Regex Queries();

    /// <param name="truncated">缓冲已滚动过，开头可能是半个控制序列或半个字符：从第一个 ESC 或换行开始。</param>
    public static byte[] Sanitize(byte[] snapshot, bool truncated)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        // Latin1 与字节一一对应，UTF-8 正文原样往返
        var text = Encoding.Latin1.GetString(snapshot);
        if (truncated)
        {
            var start = text.IndexOfAny(['\u001b', '\n']);
            text = start < 0 ? "" : text[start..];
        }
        return Encoding.Latin1.GetBytes(Queries().Replace(text, ""));
    }
}
