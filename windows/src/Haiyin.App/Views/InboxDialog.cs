using System.Globalization;
using Haiyin.App.Services;
using Haiyin.Core.Models;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>
/// 收件确认窗：顶部是聊天名与本次新增摘要；「交给谁」列出同一聊天的已有会话（最近的默认选中，
/// 在线直接投递、离线自动恢复原会话）和「开新会话」（选技能与工具）。返回会话 id（取消为 null）。
/// </summary>
internal sealed class InboxDialog
{
    private const string NewSessionTag = "__new__";

    private readonly InboxService _service;
    private readonly InboxContext _context;
    private readonly RadioButtons _targets = new();
    private readonly ComboBox _skills = new() { MinWidth = 320 };
    private readonly RadioButtons _tools = new() { MaxColumns = 2 };
    private readonly StackPanel _newPanel = new() { Spacing = 10 };
    private readonly TextBlock _error = new() { Style = Ui.Style("CriticalTextStyle"), Visibility = Visibility.Collapsed, TextWrapping = TextWrapping.Wrap };

    private InboxDialog(InboxService service, InboxContext context)
    {
        _service = service;
        _context = context;
    }

    public static async Task<string?> ShowAsync(XamlRoot root, ElementTheme theme, InboxService service, InboxContext context) =>
        await new InboxDialog(service, context).RunAsync(root, theme);

    private async Task<string?> RunAsync(XamlRoot root, ElementTheme theme)
    {
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = $"微信流收件：{_context.Chat}",
            Content = BuildContent(),
            PrimaryButtonText = "交给 AI",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
        };
        dialog.Resources["ContentDialogMaxWidth"] = 640.0;
        string? sessionId = null;
        dialog.PrimaryButtonClick += async (_, e) =>
        {
            var deferral = e.GetDeferral();
            var choice = Choice();
            dialog.IsPrimaryButtonEnabled = false;
            _error.Visibility = Visibility.Collapsed;
            try
            {
                sessionId = await Task.Run(() => _service.Execute(_context, choice));
            }
            catch (Exception ex) when (ex is InvalidOperationException or IOException or DirectoryNotFoundException or UnauthorizedAccessException or System.ComponentModel.Win32Exception or ArgumentException)
            {
                e.Cancel = true;
                _error.Text = ex.Message;
                _error.Visibility = Visibility.Visible;
                if (_targets.SelectedIndex < _context.Candidates.Count)
                {
                    // 续聊失败：切回「开新会话」方便直接重试。
                    _targets.SelectedIndex = _context.Candidates.Count;
                }
            }
            finally
            {
                dialog.IsPrimaryButtonEnabled = true;
                deferral.Complete();
            }
        };
        await Ui.ShowDialogAsync(dialog);
        return sessionId;
    }

    private InboxChoice Choice()
    {
        var tool = _tools.SelectedIndex == 1 ? SessionTool.Agy : SessionTool.Claude;
        if (_targets.SelectedItem is FrameworkElement { Tag: string id } && id != NewSessionTag)
        {
            return new InboxChoice(id, null, tool);
        }
        var skill = _skills.SelectedItem is ComboBoxItem { Tag: string s } ? s : null;
        return new InboxChoice(null, skill, tool);
    }

    private ScrollViewer BuildContent()
    {
        var panel = new StackPanel { Spacing = 12, MinWidth = 520 };

        var summary = Ui.Text(_context.Summary, "SecondaryTextStyle");
        summary.TextWrapping = TextWrapping.Wrap;
        panel.Children.Add(summary);
        var where = Ui.Text(_context.InboxDir is null ? _context.Folder.Directory : $"{_context.Folder.Directory}（临时材料已复制到这里）", "TertiaryCaptionStyle");
        where.TextWrapping = TextWrapping.Wrap;
        panel.Children.Add(where);

        panel.Children.Add(Header("交给谁"));
        foreach (var session in _context.Candidates)
        {
            _targets.Items.Add(TargetItem(session));
        }
        _targets.Items.Add(new TextBlock { Text = "开新会话", Tag = NewSessionTag });
        _targets.SelectedIndex = 0;
        _targets.SelectionChanged += (_, _) => UpdateNewPanel();
        panel.Children.Add(_targets);

        _skills.Items.Add(new ComboBoxItem { Content = "让 AI 自己选" });
        foreach (var skill in _context.Skills)
        {
            _skills.Items.Add(new ComboBoxItem { Content = $"{skill.Record.Name}（{skill.Record.Id}）", Tag = skill.Record.Id });
        }
        _skills.SelectedIndex = Math.Max(0, _context.Skills.ToList().FindIndex(s => s.Record.Id == _context.DefaultSkill) + 1);
        _skills.Header = _context.DefaultSkillSource == "memory" ? "技能（按群名记住的上次选择）" : "技能";
        _newPanel.Children.Add(_skills);

        _tools.Items.Add("Claude Code");
        _tools.Items.Add("agy");
        _tools.SelectedIndex = _context.DefaultTool == SessionTool.Agy ? 1 : 0;
        _newPanel.Children.Add(Header("用哪个 AI"));
        _newPanel.Children.Add(_tools);
        panel.Children.Add(_newPanel);
        UpdateNewPanel();

        panel.Children.Add(_error);
        return new ScrollViewer { Content = panel, MaxHeight = 560, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private StackPanel TargetItem(Session session)
    {
        var online = _service.IsOnline(session.Id);
        var box = new StackPanel { Spacing = 2, Tag = session.Id };
        var title = new TextBlock { Text = string.IsNullOrWhiteSpace(session.Title) ? "（无标题）" : session.Title, TextTrimming = TextTrimming.CharacterEllipsis, MaxWidth = 480 };
        box.Children.Add(title);
        var tool = session.Tool == SessionTool.Agy ? "agy" : "Claude Code";
        var state = online ? "进行中" : "接着上次继续";
        var when = session.UpdatedAt.ToLocalTime().ToString("MM-dd HH:mm", CultureInfo.InvariantCulture);
        box.Children.Add(Ui.Text($"{tool} · {state} · 最后活跃 {when}", "TertiaryCaptionStyle"));
        return box;
    }

    private void UpdateNewPanel() =>
        _newPanel.Visibility = _targets.SelectedIndex >= _context.Candidates.Count ? Visibility.Visible : Visibility.Collapsed;

    private static TextBlock Header(string text)
    {
        var t = Ui.Text(text);
        t.FontWeight = FontWeights.SemiBold;
        return t;
    }
}
