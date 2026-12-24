using System.Globalization;
using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Microsoft.UI.Xaml;

namespace Haiyin.App.Services;

/// <summary>左栏工作区分组的显示数据（x:Bind 用）。</summary>
public sealed class SidebarGroupItem
{
    internal SidebarGroupItem(WorkspaceGroup group)
    {
        Title = group.Title;
        OnlineText = string.Format(CultureInfo.CurrentCulture, "{0} 在线", group.OnlineCount);
        OnlineVisibility = group.OnlineCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        // 无在线会话的工作区压淡
        GroupOpacity = group.IsDimmed ? 0.45 : 1.0;
        Glyph = group.Workspace is null ? "\uE8B7" : "\uE8D5";
        Sessions = group.Sessions.Select(s => new SidebarSessionItem(s)).ToList();
    }

    public string Title { get; }
    public string OnlineText { get; }
    public Visibility OnlineVisibility { get; }
    public double GroupOpacity { get; }
    public string Glyph { get; }
    public IReadOnlyList<SidebarSessionItem> Sessions { get; }
}

/// <summary>左栏一条会话。</summary>
public sealed class SidebarSessionItem
{
    internal SidebarSessionItem(Session session)
    {
        Id = session.Id;
        Title = string.IsNullOrWhiteSpace(session.Title) ? "新对话" : session.Title;
        Detail = session.Status switch
        {
            SessionStatus.Working => "工作中",
            SessionStatus.Waiting => "等你确认",
            SessionStatus.Error => "出错了",
            SessionStatus.Done => "已回复",
            SessionStatus.Idle => "在线 · 空闲",
            _ => "未运行",
        };
        ToolLabel = session.Tool == SessionTool.Claude ? "Claude" : "agy";
        OnlineVisibility = session.IsOnline ? Visibility.Visible : Visibility.Collapsed;
        OfflineVisibility = session.IsOnline ? Visibility.Collapsed : Visibility.Visible;
    }

    public string Id { get; }
    public string Title { get; }
    public string Detail { get; }
    public string ToolLabel { get; }
    public Visibility OnlineVisibility { get; }
    public Visibility OfflineVisibility { get; }
}
