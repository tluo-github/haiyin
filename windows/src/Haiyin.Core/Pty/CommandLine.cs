using System.Text;
using System.Text.RegularExpressions;

namespace Haiyin.Core.Pty;

/// <summary>按 Windows（CommandLineToArgvW）规则拼命令行；<c>.cmd</c> / <c>.bat</c> 经 <c>cmd.exe /d /s /c</c> 启动。</summary>
public static class CommandLine
{
    public static string Build(string fileName, IReadOnlyList<string> arguments)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(fileName);
        ArgumentNullException.ThrowIfNull(arguments);
        var ext = Path.GetExtension(fileName);
        if (ext.Equals(".cmd", StringComparison.OrdinalIgnoreCase) || ext.Equals(".bat", StringComparison.OrdinalIgnoreCase))
        {
            foreach (var arg in arguments)
            {
                // cmd.exe 会解释这些字符；经批处理转发时不传自由文本，开场消息改走伪终端输入。
                if (arg.IndexOfAny(CmdSpecial) >= 0)
                {
                    throw new ArgumentException($"经 .cmd 启动时参数不能包含 cmd 特殊字符：{arg}", nameof(arguments));
                }
            }
            var inner = string.Join(' ', new[] { Quote(fileName) }.Concat(arguments.Select(Quote)));
            var comspec = Environment.GetEnvironmentVariable("ComSpec") ?? Path.Combine(Environment.SystemDirectory, "cmd.exe");
            return $"{Quote(comspec)} /d /s /c \"{inner}\"";
        }
        return string.Join(' ', new[] { Quote(fileName) }.Concat(arguments.Select(Quote)));
    }

    internal static readonly char[] CmdSpecial = ['&', '|', '<', '>', '^', '%', '!', '"', '\r', '\n'];

    /// <summary>单个参数加引号（必要时），反斜杠与引号按 CommandLineToArgvW 规则转义。</summary>
    public static string Quote(string arg)
    {
        ArgumentNullException.ThrowIfNull(arg);
        if (arg.Length > 0 && !NeedsQuotes().IsMatch(arg))
        {
            return arg;
        }
        var sb = new StringBuilder("\"");
        var backslashes = 0;
        foreach (var c in arg)
        {
            if (c == '\\')
            {
                backslashes++;
                continue;
            }
            if (c == '"')
            {
                sb.Append('\\', backslashes * 2 + 1).Append('"');
            }
            else
            {
                sb.Append('\\', backslashes).Append(c);
            }
            backslashes = 0;
        }
        sb.Append('\\', backslashes * 2).Append('"');
        return sb.ToString();
    }

    private static Regex NeedsQuotes() => NeedsQuotesRegex;

    private static readonly Regex NeedsQuotesRegex = new("[\\s\"]", RegexOptions.Compiled);
}

/// <summary>去掉 ANSI / VT 控制序列（只用于排错日志显示）。</summary>
public static partial class Ansi
{
    public static string Strip(string text) =>
        AnsiRegex().Replace(text ?? "", "").Replace("\r\n", "\n", StringComparison.Ordinal).Replace('\r', '\n');

    [GeneratedRegex(@"\x1B(?:\[[0-?]*[ -/]*[@-~]|\][^\x07\x1B]*(?:\x07|\x1B\\)|[@-Z\\-_])")]
    private static partial Regex AnsiRegex();
}
