using System.ComponentModel;
using System.Diagnostics;
using Haiyin.Core.Skills;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>「技能与卡片」：内置卡片、本地卡片、已登记技能（含各家 CLI 链接状态），支持搜索与导入技能文件夹。</summary>
public sealed partial class SkillsPage : Page
{
    private IReadOnlyList<ActionCard> _localCards = [];
    private IReadOnlyList<SkillEntry> _skills = [];

    public SkillsPage()
    {
        InitializeComponent();
        NoticeBar.IsOpen = false;
        Loaded += (_, _) => Reload();
    }

    /// <summary>内容列居中，最宽 1130。</summary>
    private void OnScrollerSizeChanged(object sender, SizeChangedEventArgs e) => PageColumn.Width = Math.Min(1130, e.NewSize.Width);

    private void Reload()
    {
        _localCards = App.Services.LoadLocalCards();
        _skills = App.Services.Skills?.List() ?? [];
        Render();
    }

    private void OnSearchChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args) => Render();

    private bool Matches(params string?[] fields)
    {
        var q = SearchBox.Text.Trim();
        return q.Length == 0 || fields.Any(f => f?.Contains(q, StringComparison.OrdinalIgnoreCase) == true);
    }

    private void Render()
    {
        BuiltinCards.Children.Clear();
        foreach (var card in CardLoader.Builtins.Where(c => Matches(c.Name, c.Summary)))
        {
            BuiltinCards.Children.Add(CardTile(card));
        }

        LocalCards.Children.Clear();
        foreach (var card in _localCards.Where(c => Matches(c.Name, c.Summary, c.Group)))
        {
            LocalCards.Children.Add(CardTile(card));
        }
        LocalCardsEmpty.Text = _localCards.Count == 0
            ? $"还没有自己的卡片。把海印卡片 JSON（与 Mac 端格式相同，只认 AI 对话型）放到 {App.Services.Paths.Cards}\\<分组>\\ 里，回到这页就能看到。"
            : "";
        LocalCardsEmpty.Visibility = _localCards.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        SkillsList.Children.Clear();
        foreach (var skill in _skills.Where(s => Matches(s.Record.Name, s.Record.Id, s.Record.Description)))
        {
            if (SkillsList.Children.Count > 0)
            {
                SkillsList.Children.Add(new Microsoft.UI.Xaml.Shapes.Rectangle { Height = 1, Margin = new Thickness(66, 0, 0, 0), Style = Ui.Style("PaneDividerStyle") });
            }
            SkillsList.Children.Add(SkillRow(skill));
        }
        SkillsCard.Visibility = SkillsList.Children.Count == 0 ? Visibility.Collapsed : Visibility.Visible;
        SkillsHeader.Text = _skills.Count == 0 ? "已登记技能" : $"已登记技能 · {_skills.Count} 个";
        SkillsEmpty.Visibility = _skills.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    private Button CardTile(ActionCard card)
    {
        var content = new StackPanel { Spacing = 6 };
        var head = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        head.Children.Add(Ui.IconTile(Ui.Icon(card.Icon is { Length: 1 } glyph ? glyph : "\uE945", CardIconStyle(card.Name), 15), 28));
        var name = new TextBlock { Text = card.Name, FontWeight = FontWeights.SemiBold, VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis };
        head.Children.Add(name);
        content.Children.Add(head);
        content.Children.Add(new TextBlock
        {
            Text = card.Summary ?? "",
            Style = Ui.Style("SecondaryTextStyle"),
            FontSize = 12.5,
            MaxLines = 3,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        var button = new Button
        {
            Content = content,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Left,
            VerticalContentAlignment = VerticalAlignment.Top,
            Padding = new Thickness(14, 12, 14, 12),
            Margin = new Thickness(0, 0, 10, 10),
            Style = Ui.Style("CardTileButtonStyle"),
        };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, "卡片 " + card.Name);
        ToolTipService.SetToolTip(button, card.Summary ?? card.Name);
        button.Click += async (_, _) => await LaunchAsync(card);
        return button;
    }

    /// <summary>同名卡片固定一种图标色。</summary>
    private static string CardIconStyle(string name)
    {
        string[] styles = ["KindReadIconStyle", "KindCommandIconStyle", "KindEditIconStyle", "KindSearchIconStyle"];
        return styles[name.Sum(c => c) % styles.Length];
    }

    private Border SkillRow(SkillEntry skill)
    {
        var grid = new Grid { ColumnSpacing = 14 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var info = new StackPanel { Spacing = 4 };
        var title = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        title.Children.Add(new TextBlock { Text = skill.Record.Name, FontWeight = FontWeights.SemiBold });
        if (skill.Record.Name != skill.Record.Id)
        {
            title.Children.Add(new TextBlock { Text = skill.Record.Id, Style = Ui.Style("TertiaryCaptionStyle"), VerticalAlignment = VerticalAlignment.Center });
        }
        info.Children.Add(title);
        if (!string.IsNullOrWhiteSpace(skill.Record.Description))
        {
            info.Children.Add(new TextBlock { Text = skill.Record.Description, Style = Ui.Style("SecondaryTextStyle"), FontSize = 12.5, MaxLines = 2, TextTrimming = TextTrimming.CharacterEllipsis });
        }
        info.Children.Add(new TextBlock
        {
            Text = skill.SourceExists ? skill.Record.Path : $"未找到原件：{skill.Record.Path}",
            Style = Ui.Style(skill.SourceExists ? "TertiaryCaptionStyle" : "CriticalTextStyle"),
            IsTextSelectionEnabled = true,
            TextWrapping = TextWrapping.Wrap,
        });

        var links = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 14 };
        foreach (var link in skill.Links)
        {
            var (glyph, style, text) = link.State switch
            {
                SkillLinkState.Linked => ("\uE73E", "SuccessIconStyle", "已链接"),
                SkillLinkState.Conflict => ("\uE7BA", "CriticalIconStyle", "位置被占用"),
                _ => ("\uE711", "CriticalIconStyle", "未链接"),
            };
            var chip = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            chip.Children.Add(Ui.Icon(glyph, style, 12));
            chip.Children.Add(new TextBlock { Text = $"{link.Target.Label} {text}", Style = Ui.Style("TertiaryCaptionStyle") });
            ToolTipService.SetToolTip(chip, link.LinkPath);
            links.Children.Add(chip);
        }
        info.Children.Add(links);
        grid.Children.Add(Ui.IconTile(Ui.Icon("\uEA86", CardIconStyle(skill.Record.Name), 17)));
        Grid.SetColumn(info, 1);
        grid.Children.Add(info);

        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
        var start = new Button { Content = "开会话", Style = Ui.Style("ChipButtonStyle"), IsEnabled = skill.SourceExists };
        start.Click += async (_, _) => await LaunchAsync(CardLoader.FromSkill(skill));
        actions.Children.Add(start);
        if (skill.SourceExists && skill.Links.Any(l => l.State == SkillLinkState.Missing))
        {
            var relink = new Button { Content = "补建链接", Style = Ui.Style("ChipButtonStyle") };
            relink.Click += (_, _) => Run(() => App.Services.Skills!.Link(skill.Record.Id), "已补建链接。");
            actions.Children.Add(relink);
        }
        var remove = new Button { Content = "移除", Style = Ui.Style("ChipButtonStyle") };
        remove.Click += async (_, _) => await RemoveAsync(skill);
        actions.Children.Add(remove);
        Grid.SetColumn(actions, 2);
        grid.Children.Add(actions);

        return new Border
        {
            Style = Ui.Style("ListRowStyle"),
            Child = grid,
        };
    }

    private async Task LaunchAsync(ActionCard card)
    {
        var sessionId = await CardLaunchDialog.ShowAsync(XamlRoot, ActualTheme, card);
        if (sessionId is not null)
        {
            App.MainWindow?.RefreshSidebar();
            Frame.Navigate(typeof(ChatPage), sessionId);
        }
    }

    private async void OnImportSkillClick(object sender, RoutedEventArgs e)
    {
        if (App.Services.Skills is null)
        {
            Notice(InfoBarSeverity.Error, "本地数据库不可用，无法登记技能。");
            return;
        }
        string? folder;
        try
        {
            folder = await Pickers.PickFolderAsync();
        }
        catch (InvalidOperationException ex)
        {
            Notice(InfoBarSeverity.Error, ex.Message);
            return;
        }
        if (folder is null)
        {
            return;
        }
        Run(() =>
        {
            var entry = App.Services.Skills.Register(folder);
            var conflicts = entry.Links.Where(l => l.State == SkillLinkState.Conflict).Select(l => l.Target.Label).ToList();
            return conflicts.Count == 0
                ? $"已登记「{entry.Record.Name}」，并链接到 Claude Code 与 agy 的技能目录。"
                : $"已登记「{entry.Record.Name}」；{string.Join("、", conflicts)} 的技能目录里已有同名文件夹，海印没有覆盖它。";
        });
    }

    private async Task RemoveAsync(SkillEntry skill)
    {
        var confirm = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = $"移除技能「{skill.Record.Name}」？",
            Content = "只会删除海印在各家技能目录里建的链接和登记，原技能文件夹里的文件不会动。",
            PrimaryButtonText = "移除",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Close,
        };
        if (await Ui.ShowDialogAsync(confirm) == ContentDialogResult.Primary)
        {
            Run(() =>
            {
                App.Services.Skills!.Unregister(skill.Record.Id);
                return $"已移除「{skill.Record.Name}」，原文件夹保持不变。";
            });
        }
    }

    private void Run(Func<string> action)
    {
        try
        {
            Notice(InfoBarSeverity.Success, action());
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or InvalidOperationException or Win32Exception)
        {
            Notice(InfoBarSeverity.Error, ex.Message);
        }
        Reload();
    }

    private void Run(Func<SkillEntry> action, string success) => Run(() =>
    {
        action();
        return success;
    });

    private void Notice(InfoBarSeverity severity, string message)
    {
        NoticeBar.Severity = severity;
        NoticeBar.Message = message;
        NoticeBar.IsOpen = true;
    }

    private void OnOpenCardsFolderClick(object sender, RoutedEventArgs e)
    {
        Directory.CreateDirectory(App.Services.Paths.Cards);
        using var _ = Process.Start(new ProcessStartInfo("explorer.exe") { ArgumentList = { App.Services.Paths.Cards }, UseShellExecute = false });
    }
}
