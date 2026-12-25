using Haiyin.Core.Models;

namespace Haiyin.Core.Hosting;

/// <summary>按下 Esc 那一刻的界面与会话状态。</summary>
public sealed record EscapeKeyContext
{
    /// <summary>会话进程在跑。</summary>
    public required bool Running { get; init; }
    /// <summary>会话状态（见 <see cref="SessionStatus"/>）。</summary>
    public required string? Status { get; init; }
    /// <summary>同时按着 Ctrl / Alt / Shift / Win 任一键。</summary>
    public bool HasModifiers { get; init; }
    /// <summary>按住不放产生的重复按键。</summary>
    public bool IsRepeat { get; init; }
    /// <summary>有对话框、图片 / 文档预览、菜单等弹层开着（Esc 应先关它们）。</summary>
    public bool HasOverlay { get; init; }
    /// <summary>输入法正在组字（Esc 应先取消候选）。</summary>
    public bool IsComposing { get; init; }
}

/// <summary>单会话页按 Esc 是否打断 AI（W15，对齐 Mac T224 同名策略）。纯函数，方便单测。</summary>
public static class EscapeInterruptPolicy
{
    /// <summary>两次打断的最小间隔：Claude 连收两个 Esc 会打开「回退」菜单。</summary>
    public static readonly TimeSpan MinInterval = TimeSpan.FromMilliseconds(300);

    public static bool ShouldInterrupt(EscapeKeyContext context, DateTimeOffset now, DateTimeOffset? lastInterrupt)
    {
        ArgumentNullException.ThrowIfNull(context);
        return context is { Running: true, Status: SessionStatus.Working, HasModifiers: false, IsRepeat: false, HasOverlay: false, IsComposing: false }
            && (lastInterrupt is not { } last || now - last >= MinInterval);
    }
}
