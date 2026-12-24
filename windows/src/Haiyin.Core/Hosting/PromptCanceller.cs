namespace Haiyin.Core.Hosting;

/// <summary>按 Esc 取消终端询问弹窗的节奏。</summary>
public sealed record PromptCancelOptions(int MaxEscapes, TimeSpan EscapeInterval, TimeSpan Timeout, TimeSpan PostCancelDelay)
{
    /// <summary>
    /// agy（同 Mac 端 T211）：多题询问时第一下 Esc 可能只是「跳过」，最多按 6 次、间隔 0.35 秒、总等 4 秒。
    /// </summary>
    public static readonly PromptCancelOptions Agy = new(6, TimeSpan.FromMilliseconds(350), TimeSpan.FromSeconds(4), TimeSpan.FromMilliseconds(300));

    /// <summary>
    /// Claude Code：连按两次 Esc 会打开「回退到上一条」菜单，所以最多按 2 次、间隔拉长到 1.5 秒、总等 5 秒。
    /// </summary>
    public static readonly PromptCancelOptions Claude = new(2, TimeSpan.FromMilliseconds(1500), TimeSpan.FromSeconds(5), TimeSpan.FromMilliseconds(400));
}

/// <summary>
/// 方案 B：先按 Esc 取消终端里的询问弹窗，确认弹窗已关闭（hooks 或会话记录给出信号）后再投递回答；
/// 超时就明确报错，绝不盲发文本破坏终端状态。
/// </summary>
public static class PromptCanceller
{
    public const string TimeoutMessage = "没能取消终端里的询问弹窗，请点「在终端打开」直接作答。";

    /// <summary>返回弹窗是否已确认关闭（关闭后已等过 <see cref="PromptCancelOptions.PostCancelDelay"/>）。</summary>
    public static async Task<bool> CancelAsync(
        Action sendEscape,
        Func<bool> isDismissed,
        PromptCancelOptions options,
        TimeProvider? clock = null,
        Func<TimeSpan, Task>? delay = null)
    {
        ArgumentNullException.ThrowIfNull(sendEscape);
        ArgumentNullException.ThrowIfNull(isDismissed);
        ArgumentNullException.ThrowIfNull(options);
        clock ??= TimeProvider.System;
        delay ??= ts => Task.Delay(ts);
        var poll = TimeSpan.FromMilliseconds(50);
        var deadline = clock.GetUtcNow() + options.Timeout;

        async Task<bool> WaitUntil(DateTimeOffset until)
        {
            while (true)
            {
                if (isDismissed())
                {
                    return true;
                }
                var left = until - clock.GetUtcNow();
                if (left <= TimeSpan.Zero)
                {
                    return false;
                }
                await delay(left < poll ? left : poll).ConfigureAwait(false);
            }
        }

        var dismissed = false;
        for (var attempt = 0; attempt < Math.Max(1, options.MaxEscapes) && !dismissed; attempt++)
        {
            if (clock.GetUtcNow() >= deadline)
            {
                break;
            }
            sendEscape();
            var step = clock.GetUtcNow() + options.EscapeInterval;
            dismissed = await WaitUntil(step < deadline ? step : deadline).ConfigureAwait(false);
        }
        // Esc 按完了还没等到信号，就继续监听到总超时（不再多按）。
        if (!dismissed)
        {
            dismissed = await WaitUntil(deadline).ConfigureAwait(false);
        }
        if (dismissed && options.PostCancelDelay > TimeSpan.Zero)
        {
            await delay(options.PostCancelDelay).ConfigureAwait(false);
        }
        return dismissed;
    }
}
