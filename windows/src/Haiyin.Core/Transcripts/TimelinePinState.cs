namespace Haiyin.Core.Transcripts;

/// <summary>
/// 时间线贴底 / 离底状态机（W15，对齐 Mac 端 <c>ChatScrollPinState</c>）：
/// <list type="bullet">
/// <item>只有用户往上翻才离底；内容变高、工具块折叠、底部状态条显隐都不算；</item>
/// <item>贴底时来新消息继续追底；离底时不拽回，只亮「↓ 新消息」；</item>
/// <item>滚回底部或点浮标后恢复贴底并清掉未读。</item>
/// </list>
/// 不是线程安全的，在 UI 线程调用。
/// </summary>
public sealed class TimelinePinState
{
    /// <summary>离底部不超过这么多就算贴底。</summary>
    public const double BottomThreshold = 60;

    private double _lastOffset;

    public bool Pinned { get; private set; } = true;

    /// <summary>离底期间来了新消息（显示浮标）。</summary>
    public bool HasUnread { get; private set; }

    /// <summary>滚动位置变了。<paramref name="scrollable"/> 是最大可滚动偏移。</summary>
    public void OnScrolled(double offset, double scrollable)
    {
        if (IsAtBottom(offset, scrollable))
        {
            JumpToBottom();
        }
        else if (offset < _lastOffset - 0.5)
        {
            Pinned = false;
        }
        _lastOffset = offset;
    }

    /// <summary>用户自己展开了折叠内容：高度变了但不该追底，按当前位置重新判定。</summary>
    public void OnUserExpanded(double offset, double scrollable)
    {
        Pinned = IsAtBottom(offset, scrollable);
        _lastOffset = offset;
    }

    /// <summary>末尾有更新，返回是否要滚到底部；<paramref name="isMessage"/> 为 false（只是工具步骤）时离底不亮浮标。</summary>
    public bool OnTailChanged(bool isMessage)
    {
        HasUnread |= !Pinned && isMessage;
        return Pinned;
    }

    /// <summary>主动回到底部（点浮标、自己发了消息、换会话文件）。</summary>
    public void JumpToBottom()
    {
        Pinned = true;
        HasUnread = false;
    }

    private static bool IsAtBottom(double offset, double scrollable) => offset >= scrollable - BottomThreshold;
}
