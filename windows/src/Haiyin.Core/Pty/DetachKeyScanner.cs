using System.Text.RegularExpressions;

namespace Haiyin.Core.Pty;

/// <summary>
/// 从键盘输入流里认出脱附键 <c>Ctrl+]</c>，其余原样转发。Windows 终端可能用三种写法上报它：
/// 单字节 <c>0x1D</c>、Win32 输入模式 <c>ESC[Vk;Sc;29;1;Cs;Rc_</c>、扩展键盘协议 <c>ESC[93;5u</c>。
/// </summary>
public sealed partial class DetachKeyScanner
{
    [GeneratedRegex(@"\x1d|\x1b\[[0-9]+;[0-9]+;29;1;[0-9]+;[0-9]+_|\x1b\[93;5(?::[12])?u")]
    private static partial Regex Detach();

    [GeneratedRegex(@"\x1b(?:\[[0-9;:]*)?\z")]
    private static partial Regex Unfinished();

    // 上一段末尾没收完的控制序列（已经转发出去了，只用来跨段识别；不能扣着，否则单按 Esc 会失灵）
    private string _carry = "";

    /// <summary>返回要转发的内容，以及是否按了脱附键（其后的内容丢弃）。</summary>
    public (string Forward, bool Detached) Scan(string input)
    {
        ArgumentNullException.ThrowIfNull(input);
        var all = _carry + input;
        if (Detach().Match(all) is { Success: true } hit)
        {
            return (input[..Math.Max(0, hit.Index - _carry.Length)], true);
        }
        _carry = Unfinished().Match(all) is { Success: true, Length: <= 64 } tail ? tail.Value : "";
        return (input, false);
    }
}
