using System.Globalization;
using Haiyin.App.Services;
using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

namespace Haiyin.App.Views;

/// <summary>工作区管理页（W08）：中文名 / 图标 / 色标 / 备注 / 默认工具、上下移排序、隐藏恢复、删除登记与快捷动作。</summary>
public sealed partial class WorkspacesPage : Page
{
    private string? _highlightId;

    public WorkspacesPage()
    {
        InitializeComponent();
        NoticeBar.IsOpen = false;
    }

    /// <summary>可带一个工作区 id：打开后高亮并滚到它（左栏「编辑」、添加时已存在）。</summary>
    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        _highlightId = e?.Parameter as string;
        Reload();
    }

    /// <summary>内容列居中，最宽 1130。</summary>
    private void OnScrollerSizeChanged(object sender, SizeChangedEventArgs e) => PageColumn.Width = Math.Min(1130, e.NewSize.Width);

    /// <summary>左栏改了工作区（排序 / 隐藏 / 编辑）时同步过来。</summary>
    internal void Refresh() => Reload();

    /// <summary>重新读库并重画；<paramref name="refreshSidebar"/> 时同时刷新左栏。</summary>
    private void Reload(bool refreshSidebar = false)
    {
        VisibleList.Children.Clear();
        HiddenList.Children.Clear();
        var store = App.Services.Workspaces;
        var sessions = App.Services.Sessions?.List() ?? [];
        var all = WorkspaceGroups.Sort(store?.List(includeHidden: true) ?? []);
        var visible = all.Where(w => !w.Hidden).ToList();
        var hidden = all.Where(w => w.Hidden).ToList();
        FrameworkElement? highlighted = null;
        for (var i = 0; i < visible.Count; i++)
        {
            var card = Card(visible[i], sessions, isFirst: i == 0, isLast: i == visible.Count - 1);
            AddRow(VisibleList, card);
            highlighted = visible[i].Id == _highlightId ? card : highlighted;
        }
        foreach (var ws in hidden)
        {
            var card = Card(ws, sessions, isFirst: true, isLast: true);
            AddRow(HiddenList, card);
            highlighted = ws.Id == _highlightId ? card : highlighted;
        }
        VisibleEmpty.Visibility = visible.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        VisibleCard.Visibility = visible.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        CountText.Text = string.Format(CultureInfo.CurrentCulture, "工作区 · {0} 个文件夹", all.Count);
        HiddenCard.Visibility = HiddenHeader.Visibility = hidden.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        if (highlighted is not null)
        {
            highlighted.Loaded += (_, _) => highlighted.StartBringIntoView(new BringIntoViewOptions { VerticalAlignmentRatio = 0.3 });
        }
        if (refreshSidebar)
        {
            App.MainWindow?.RefreshSidebar();
        }
    }

    /// <summary>同一张大卡片里逐行排，行间细线。</summary>
    private static void AddRow(StackPanel list, FrameworkElement row)
    {
        if (list.Children.Count > 0)
        {
            list.Children.Add(new Microsoft.UI.Xaml.Shapes.Rectangle { Height = 1, Margin = new Thickness(66, 0, 0, 0), Style = Ui.Style("PaneDividerStyle") });
        }
        list.Children.Add(row);
    }

    private Border Card(Workspace ws, IReadOnlyList<Session> sessions, bool isFirst, bool isLast)
    {
        var mine = sessions.Where(s => s.WorkspaceId == ws.Id).ToList();
        var online = mine.Count(s => s.IsOnline);

        var grid = new Grid { ColumnSpacing = 14 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var icon = Ui.Icon(WorkspaceLook.GlyphOf(ws.Icon), "WorkspaceIconDefaultStyle", 20);
        if (WorkspaceBrushes.For(ws) is { } brush)
        {
            icon.Foreground = brush;
        }
        grid.Children.Add(Ui.IconTile(icon));

        var info = new StackPanel { Spacing = 3 };
        var title = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        title.Children.Add(new TextBlock { Text = ws.Name, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis });
        if (online > 0)
        {
            var pill = new Border { Style = Ui.Style("OnlinePillBorderStyle") };
            pill.Child = new TextBlock { Text = string.Format(CultureInfo.CurrentCulture, "{0} 在线", online), Style = Ui.Style("OnlinePillTextStyle") };
            title.Children.Add(pill);
        }
        info.Children.Add(title);
        if (!string.IsNullOrWhiteSpace(ws.Note))
        {
            info.Children.Add(new TextBlock { Text = ws.Note, Style = Ui.Style("SecondaryTextStyle"), FontSize = 12.5, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis });
        }
        title.Children.Add(new TextBlock
        {
            Text = ws.Path,
            Style = Ui.Style("TertiaryCaptionStyle"),
            FontFamily = Ui.Mono,
            IsTextSelectionEnabled = true,
            TextWrapping = TextWrapping.NoWrap,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var meta = string.Format(CultureInfo.CurrentCulture, "共 {0} 个会话", mine.Count);
        if (ws.PreferredTool is { } preferred)
        {
            meta += " · 默认用 " + (preferred == SessionTool.Claude ? "Claude Code" : "agy");
        }
        else if (ws.LastTool is { } last)
        {
            meta += " · 上次用 " + (last == SessionTool.Claude ? "Claude Code" : "agy");
        }
        if (!Directory.Exists(ws.Path))
        {
            meta += " · 文件夹不存在";
        }
        info.Children.Add(new TextBlock { Text = meta, Style = Ui.Style("TertiaryCaptionStyle") });
        Grid.SetColumn(info, 1);
        grid.Children.Add(info);

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        var start = new Button { Content = "新会话", Style = Ui.Style("ChipButtonStyle"), Margin = new Thickness(0, 0, 6, 0) };
        start.Click += (_, _) => App.MainWindow?.OpenNewChat(ws.Id);
        actions.Children.Add(start);
        actions.Children.Add(ActionButton("\uE838", "在资源管理器打开", () =>
        {
            if (!SessionActions.OpenInExplorer(ws.Path))
            {
                ShowNotice(InfoBarSeverity.Warning, "打不开文件夹", "文件夹不存在：" + ws.Path);
            }
        }));
        actions.Children.Add(ActionButton("\uE756", "在终端打开", () =>
        {
            if (WorkspaceActions.OpenTerminal(ws.Path) is { } error)
            {
                ShowNotice(InfoBarSeverity.Warning, "没能打开终端", error);
            }
        }));
        if (!ws.Hidden)
        {
            actions.Children.Add(ActionButton("\uE70E", "上移", () => { WorkspaceActions.Move(ws, -1); Reload(refreshSidebar: true); }, enabled: !isFirst));
            actions.Children.Add(ActionButton("\uE70D", "下移", () => { WorkspaceActions.Move(ws, 1); Reload(refreshSidebar: true); }, enabled: !isLast));
        }
        actions.Children.Add(ActionButton("\uE70F", "编辑", async () =>
        {
            if (await WorkspaceActions.EditAsync(XamlRoot, ActualTheme, ws))
            {
                _highlightId = ws.Id;
                Reload(refreshSidebar: true);
            }
        }));

        var more = new MenuFlyout();
        var toggle = new MenuFlyoutItem
        {
            Text = ws.Hidden ? "恢复在左栏显示" : "在左栏隐藏",
            Icon = new FontIcon { Glyph = ws.Hidden ? "\uE7B3" : "\uED1A" },
        };
        toggle.Click += (_, _) => { WorkspaceActions.SetHidden(ws, !ws.Hidden); Reload(refreshSidebar: true); };
        more.Items.Add(toggle);
        more.Items.Add(new MenuFlyoutSeparator());
        var delete = new MenuFlyoutItem { Text = "删除工作区登记…", Icon = new FontIcon { Glyph = "\uE74D" } };
        delete.Click += async (_, _) =>
        {
            if (await WorkspaceActions.DeleteAsync(XamlRoot, ActualTheme, ws))
            {
                ShowNotice(InfoBarSeverity.Success, "已删除登记", $"「{ws.Name}」的文件夹和历史会话都还在。");
                Reload(refreshSidebar: true);
            }
        };
        more.Items.Add(delete);
        var moreButton = ActionButton("\uE712", "更多", () => { });
        moreButton.Flyout = more;
        actions.Children.Add(moreButton);
        Grid.SetColumn(actions, 2);
        grid.Children.Add(actions);

        return new Border
        {
            Style = Ui.Style(ws.Id == _highlightId ? "ListRowHighlightStyle" : "ListRowStyle"),
            Child = grid,
            Opacity = ws.Hidden ? 0.75 : 1,
        };
    }

    private static Button ActionButton(string glyph, string tooltip, Action onClick, bool enabled = true)
    {
        var button = Ui.SubtleButton(glyph, null, tooltip, (_, _) => onClick());
        button.Padding = new Thickness(8, 6, 8, 6);
        if (!enabled)
        {
            // 不用禁用态：SubtleButton 禁用时在暗夜下有灰底，改成淡出且不可点
            button.Opacity = 0.3;
            button.IsHitTestVisible = false;
            button.IsTabStop = false;
        }
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, tooltip);
        return button;
    }

    private async void OnAddClick(object sender, RoutedEventArgs e)
    {
        try
        {
            if (await Pickers.PickFolderAsync() is not { } folder)
            {
                return;
            }
            if (WorkspaceActions.Add(folder, out var existed) is not { } ws)
            {
                return;
            }
            _highlightId = ws.Id;
            if (existed)
            {
                ShowNotice(InfoBarSeverity.Informational, "这个文件夹已经登记过了", $"就是下面高亮的「{ws.Name}」{(ws.Hidden ? "（目前隐藏着）" : "")}。");
            }
            Reload(refreshSidebar: true);
        }
        catch (InvalidOperationException ex)
        {
            ShowNotice(InfoBarSeverity.Error, "没打开选择框", ex.Message);
        }
    }

    private void OnResetOrderClick(object sender, RoutedEventArgs e)
    {
        App.Services.Workspaces?.ResetSortOrder();
        Reload(refreshSidebar: true);
    }

    private void ShowNotice(InfoBarSeverity severity, string title, string message)
    {
        NoticeBar.Severity = severity;
        NoticeBar.Title = title;
        NoticeBar.Message = message;
        NoticeBar.IsOpen = true;
    }
}
