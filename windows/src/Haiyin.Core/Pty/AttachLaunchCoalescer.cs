namespace Haiyin.Core.Pty;

/// <summary>「在终端打开」点击去重结果。</summary>
public enum AttachLaunchDecision
{
    /// <summary>允许新开一个终端附着标签。</summary>
    LaunchNew,
    /// <summary>同一会话正在拉起或处于冷却窗口内，直接忽略连点。</summary>
    IgnoreDuplicate,
    /// <summary>该会话已有活跃外部终端附着，只把已有终端提到前台，不新开标签。</summary>
    FocusExisting,
}

/// <summary>
/// 「在终端打开」防连点与重复附着去重器（纯逻辑，便于单测）：
/// <list type="bullet">
/// <item>已有活跃附着客户端 → 返回 <see cref="AttachLaunchDecision.FocusExisting"/>；</item>
/// <item>正在拉起中或距上次成功拉起不足冷却窗口（默认 2 秒）→ 返回 <see cref="AttachLaunchDecision.IgnoreDuplicate"/>；</item>
/// <item>不同会话之间互不干扰。</item>
/// </list>
/// </summary>
public sealed class AttachLaunchCoalescer(TimeSpan? cooldown = null, TimeProvider? clock = null)
{
    public static readonly TimeSpan DefaultCooldown = TimeSpan.FromSeconds(2);

    private readonly TimeSpan _cooldown = cooldown ?? DefaultCooldown;
    private readonly TimeProvider _clock = clock ?? TimeProvider.System;
    private readonly Lock _gate = new();
    private readonly HashSet<string> _inFlight = new(StringComparer.Ordinal);
    private readonly Dictionary<string, DateTimeOffset> _lastLaunched = new(StringComparer.Ordinal);

    public AttachLaunchDecision TryBegin(string sessionId, bool hasActiveClient)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sessionId);
        lock (_gate)
        {
            if (hasActiveClient)
            {
                return AttachLaunchDecision.FocusExisting;
            }
            if (_inFlight.Contains(sessionId))
            {
                return AttachLaunchDecision.IgnoreDuplicate;
            }
            var now = _clock.GetUtcNow();
            if (_lastLaunched.TryGetValue(sessionId, out var last) && now - last < _cooldown)
            {
                return AttachLaunchDecision.IgnoreDuplicate;
            }
            _inFlight.Add(sessionId);
            return AttachLaunchDecision.LaunchNew;
        }
    }

    public void Complete(string sessionId, bool launched)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(sessionId);
        lock (_gate)
        {
            _inFlight.Remove(sessionId);
            if (launched)
            {
                _lastLaunched[sessionId] = _clock.GetUtcNow();
            }
        }
    }
}
