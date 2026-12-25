using Haiyin.Core.Pty;

namespace Haiyin.Core.Hosting;

/// <summary>
/// 把一条消息送进 CLI 的输入框。普通消息走括号粘贴；单行斜杠命令（<c>/clear</c>、<c>/compact 保留要点</c>）
/// 直接打字再单独按回车，由 CLI 自己的命令栏处理。
/// </summary>
public static class PromptInput
{
    /// <summary>斜杠命令打完字到按回车的间隔：等命令菜单筛选好，回车也不会被并进粘贴里。</summary>
    internal static readonly TimeSpan SlashEnterDelay = TimeSpan.FromMilliseconds(200);

    /// <summary>
    /// 单行斜杠命令的命令名（小写、不含 <c>/</c>），不是则为 null。首词里不能再有 <c>/</c>，
    /// 免得把 <c>/c/Users/a.png</c> 这样的路径和 <c>//</c> 注释当成命令（规则同 Mac 端）。
    /// </summary>
    public static string? SlashCommandName(string? text)
    {
        var trimmed = (text ?? "").Trim();
        if (!trimmed.StartsWith('/') || trimmed.AsSpan().IndexOfAny('\r', '\n') >= 0)
        {
            return null;
        }
        var end = 1;
        while (end < trimmed.Length && !char.IsWhiteSpace(trimmed[end]))
        {
            end++;
        }
        var name = trimmed[1..end];
        return name.Length == 0 || name.Contains('/', StringComparison.Ordinal) ? null : name.ToLowerInvariant();
    }

    public static bool IsSlashCommand(string? text) => SlashCommandName(text) is not null;

    /// <summary>是否会新建空白会话的重置斜杠命令（/clear、/new、/reset）。</summary>
    public static bool IsResetSlashCommand(string? text) => SlashCommandName(text) is "clear" or "new" or "reset";

    /// <summary>
    /// 发出后没见到提交 hook 时能否补一次回车。斜杠命令在 CLI 本地执行、不触发提交 hook，
    /// 补回车只会误选命令弹出的菜单，所以不补。
    /// </summary>
    public static bool ShouldConfirmSubmit(string? text) => !IsSlashCommand(text);

    internal static void Send(string text, Action<string> write, Action<TimeSpan> sleep)
    {
        if (!IsSlashCommand(text))
        {
            write(ConPtySession.PasteSequence(text));
            return;
        }
        write(text.Trim());
        sleep(SlashEnterDelay);
        write("\r");
    }
}
