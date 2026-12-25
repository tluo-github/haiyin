using System.Globalization;
using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Microsoft.UI.Xaml;

namespace Haiyin.App.Services;

/// <summary>左栏工作区分组的显示数据（x:Bind 用）。颜色全在 XAML 里走主题资源，这里只给可见性。</summary>
public sealed class SidebarGroupItem
{
    internal SidebarGroupItem(SidebarGroupView view, string? selectedSessionId)
    {
        var group = view.Group;
        Key = view.Key;
        Title = group.Title;
        Path = group.Workspace?.Path;
        HasWorkspace = group.Workspace is not null;
        // 状态胶囊：出错 > 等回复 > 在线，只显一个
        (ErrorPill, WaitingPill, OnlinePill) = group switch
        {
            { ErrorCount: > 0 } => (Visibility.Visible, Visibility.Collapsed, Visibility.Collapsed),
            { WaitingCount: > 0 } => (Visibility.Collapsed, Visibility.Visible, Visibility.Collapsed),
            { OnlineCount: > 0 } => (Visibility.Collapsed, Visibility.Collapsed, Visibility.Visible),
            _ => (Visibility.Collapsed, Visibility.Collapsed, Visibility.Collapsed),
        };
        ErrorText = Count(group.ErrorCount, "出错");
        WaitingText = Count(group.WaitingCount, "等回复");
        OnlineText = Count(group.OnlineCount, "在线");
        // 无在线会话的工作区适度压淡
        GroupOpacity = group.IsDimmed ? 0.65 : 1.0;
        TitleOpacity = 1.0;
        Glyph = group.Workspace is null ? "\uE8B7" : WorkspaceLook.GlyphOf(group.Workspace.Icon);
        ColorBrush = WorkspaceBrushes.For(group.Workspace?.Color);
        DefaultIconVisibility = ColorBrush is null ? Visibility.Visible : Visibility.Collapsed;
        ColorIconVisibility = ColorBrush is null ? Visibility.Collapsed : Visibility.Visible;
        Chevron = view.Collapsed ? "\uE76C" : "\uE70D";
        Sessions = view.Visible.Select(s => new SidebarSessionItem(s, s.Id == selectedSessionId)).ToList();
        RemainingOffline = view.RemainingOffline;
        LoadMoreText = string.Format(CultureInfo.CurrentCulture, "加载更多（剩余 {0} 条）", view.RemainingOffline);
        LoadMoreVisibility = view.RemainingOffline > 0 ? Visibility.Visible : Visibility.Collapsed;
        var note = string.IsNullOrWhiteSpace(group.Workspace?.Note) ? "" : $"\n{group.Workspace!.Note}";
        ToolTip = Path is null ? Title : $"{Title}{note}\n{Path}";
    }

    public string Key { get; }
    public string Title { get; }
    public string? Path { get; }
    public bool HasWorkspace { get; }
    public string ToolTip { get; }
    public Visibility OnlinePill { get; }
    public Visibility WaitingPill { get; }
    public Visibility ErrorPill { get; }
    public string OnlineText { get; }
    public string WaitingText { get; }
    public string ErrorText { get; }
    public double GroupOpacity { get; }
    public double TitleOpacity { get; }
    public string Glyph { get; }
    /// <summary>色标画刷；没设色标为 null，此时用主题默认色的那个图标。</summary>
    public Microsoft.UI.Xaml.Media.Brush? ColorBrush { get; }
    public Visibility DefaultIconVisibility { get; }
    public Visibility ColorIconVisibility { get; }
    public string Chevron { get; }
    public IReadOnlyList<SidebarSessionItem> Sessions { get; }
    public int RemainingOffline { get; }
    public string LoadMoreText { get; }
    public Visibility LoadMoreVisibility { get; }

    internal static string Count(int n, string label) => string.Format(CultureInfo.CurrentCulture, "{0} {1}", n, label);
}

/// <summary>左栏一条会话：五态圆点、选中高亮、悬停说明。</summary>
public sealed class SidebarSessionItem
{
    internal SidebarSessionItem(Session session, bool selected)
    {
        Session = session;
        Id = session.Id;
        Title = string.IsNullOrWhiteSpace(session.Title) ? "新对话" : session.Title;
        var status = session.Status switch
        {
            SessionStatus.Working => "工作中",
            SessionStatus.Waiting => "等你回复",
            SessionStatus.Error => "出错了",
            SessionStatus.Done => "已回复",
            SessionStatus.Idle => "在线 · 空闲",
            _ => "离线",
        };
        ToolLabel = session.Tool == SessionTool.Claude ? "Claude" : "agy";
        IsOnline = session.IsOnline;
        var last = session.UpdatedAt == default ? "" : $"\n最近活动：{session.UpdatedAt.ToLocalTime():yyyy-MM-dd HH:mm}";
        ToolTip = $"{Title}\n{ToolLabel} · {status}\n{session.Cwd}{last}";

        WorkingDot = Show(session.Status == SessionStatus.Working);
        WaitingDot = Show(session.Status == SessionStatus.Waiting);
        ErrorDot = Show(session.Status == SessionStatus.Error);
        ReadyDot = Show(session.Status is SessionStatus.Done or SessionStatus.Idle);
        OfflineDot = Show(!session.IsOnline);
        IsWorking = session.Status == SessionStatus.Working;
        SelectedVisibility = Show(selected);
        TitleOpacity = session.IsOnline ? 1.0 : 0.85;
    }

    internal Session Session { get; }
    public string Id { get; }
    public string Title { get; }
    public string ToolLabel { get; }
    public string ToolTip { get; }
    public bool IsOnline { get; }
    public bool IsWorking { get; }
    public Visibility WorkingDot { get; }
    public Visibility WaitingDot { get; }
    public Visibility ErrorDot { get; }
    public Visibility ReadyDot { get; }
    public Visibility OfflineDot { get; }
    public Visibility SelectedVisibility { get; }
    public double TitleOpacity { get; }

    private static Visibility Show(bool value) => value ? Visibility.Visible : Visibility.Collapsed;
}
