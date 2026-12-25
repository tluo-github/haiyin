using System.ComponentModel;
using Haiyin.Core.Models;
using Haiyin.Core.Sidebar;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Haiyin.App.Views;

/// <summary>
/// 新建对话轻弹窗（W12，替代原来的整页跳转）：不打断当前阅读。
/// 带工作区打开时预填目录并预选 <c>preferred_tool ?? last_tool ?? 全局默认</c>；否则给最近工作区芯片 +「选择文件夹」。
/// 第一句话可留空，Ctrl+Enter 直接开始。成功返回新会话 id，取消返回 null。
/// </summary>
internal sealed class NewChatDialog
{
    private const string DefaultModelLabel = "默认（不指定）";
    private static readonly string[] ClaudeModelPresets = [DefaultModelLabel, "claude-opus-5-6", "claude-sonnet-5-5", "claude-haiku-5-5"];
    private static readonly string[] AgyModelPresets = [DefaultModelLabel, "gemini-4-neon-high", "gemini-4-helium-high", "gemini-4-carbon-high"];

    private readonly ContentDialog _dialog;
    private readonly TextBox _folder;
    private readonly RadioButtons _tools;
    private readonly ComboBox _model;
    private readonly TextBox _message;
    private readonly ComboBox _role;
    private readonly ComboBox _account;
    private readonly Grid _options;
    private string _roleKey = "";
    private SessionTool? _accountTool;
    private SessionTool? _modelTool;
    private string? _pickedClaudeAccount;
    private string? _pickedAgyAccount;
    private bool _refreshingAccounts;
    private bool _starting;
    private readonly InfoBar _ready;
    private readonly InfoBar _error;
    private readonly ProgressRing _ring;
    private string? _sessionId;
    private bool _wantTools;

    private NewChatDialog(XamlRoot root, ElementTheme theme, Workspace? preset)
    {
        _folder = new TextBox { PlaceholderText = "选一个文件夹，AI 会在这里读写文件", MinWidth = 340 };
        var pick = new Button { Content = Labeled("\uE8B7", "选择文件夹") };
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(pick, "选择文件夹");
        pick.Click += async (_, _) => await PickFolderAsync();
        var folderRow = new Grid { ColumnSpacing = 8 };
        folderRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        folderRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        folderRow.Children.Add(_folder);
        Grid.SetColumn(pick, 1);
        folderRow.Children.Add(pick);

        _tools = new RadioButtons { Header = "用哪个 AI", MaxColumns = 2 };
        _tools.Items.Add("Claude Code");
        _tools.Items.Add("agy");
        _tools.SelectedIndex = App.Services.DefaultTool == SessionTool.Agy ? 1 : 0;

        _model = new ComboBox
        {
            Header = "模型（可选）",
            IsEditable = true,
            PlaceholderText = "跟随 CLI 默认",
            HorizontalAlignment = HorizontalAlignment.Stretch,
        };

        _role = new ComboBox { Header = "角色", HorizontalAlignment = HorizontalAlignment.Stretch };
        _account = new ComboBox { Header = "Claude 账号", HorizontalAlignment = HorizontalAlignment.Stretch };
        _pickedClaudeAccount = App.Services.DefaultClaudeAccount;
        _pickedAgyAccount = App.Services.DefaultAgyAccount ?? App.Services.AgyAccounts.CurrentProfileName();

        _message = new TextBox
        {
            Header = "第一句话（可不填，Ctrl + Enter 开始）",
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            MinHeight = 90,
            MaxHeight = 220,
            PlaceholderText = "比如：帮我看看这个项目是做什么的",
        };
        _message.PreviewKeyDown += OnMessageKeyDown;

        _ready = new InfoBar { Severity = InfoBarSeverity.Warning, IsClosable = false, Title = "还差几步才能开始" };
        var toolsLink = new Button { Content = "去「权限与工具」" };
        toolsLink.Click += (_, _) =>
        {
            _wantTools = true;
            _dialog!.Hide();
        };
        _ready.ActionButton = toolsLink;
        _error = new InfoBar { Severity = InfoBarSeverity.Error, IsClosable = true, Title = "没能启动" };
        _ring = new ProgressRing { IsActive = false, Width = 18, Height = 18, HorizontalAlignment = HorizontalAlignment.Left };

        var panel = new StackPanel { Spacing = 12, MinWidth = 460 };
        panel.Children.Add(_ready);
        if (preset is not null)
        {
            // 从工作区进来：显示中文名 + 路径，目录已填好
            var head = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            var icon = Ui.Icon(WorkspaceLook.GlyphOf(preset.Icon), "WorkspaceIconDefaultStyle", 16);
            if (Services.WorkspaceBrushes.For(preset) is { } brush)
            {
                icon.Foreground = brush;
            }
            head.Children.Add(icon);
            head.Children.Add(new TextBlock { Text = preset.Name, Style = Ui.Style("BodyStrongTextBlockStyle") });
            var card = new StackPanel { Spacing = 2 };
            card.Children.Add(head);
            card.Children.Add(new TextBlock { Text = preset.Path, Style = Ui.Style("TertiaryCaptionStyle"), TextWrapping = TextWrapping.Wrap });
            panel.Children.Add(new Border { Style = Ui.Style("WorkspaceCardStyle"), Child = card });
            _folder.Text = preset.Path;
            var tool = preset.SuggestedTool ?? App.Services.DefaultTool;
            _tools.SelectedIndex = tool == SessionTool.Agy ? 1 : 0;
        }
        else
        {
            panel.Children.Add(new TextBlock { Text = "工作目录", Style = Ui.Style("BodyStrongTextBlockStyle") });
            panel.Children.Add(folderRow);
            var recent = WorkspaceGroups.Sort(App.Services.Workspaces?.List() ?? []).Take(8).ToList();
            if (recent.Count > 0)
            {
                var chips = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                foreach (var ws in recent)
                {
                    var chip = new Button { Content = ws.Name, Padding = new Thickness(10, 3, 10, 3) };
                    ToolTipService.SetToolTip(chip, ws.Path);
                    chip.Click += (_, _) =>
                    {
                        _folder.Text = ws.Path;
                        var tool = ws.SuggestedTool ?? App.Services.DefaultTool;
                        _tools.SelectedIndex = tool == SessionTool.Agy ? 1 : 0;
                    };
                    chips.Children.Add(chip);
                }
                panel.Children.Add(new ScrollViewer
                {
                    Content = chips,
                    HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                    VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
                    HorizontalScrollMode = ScrollMode.Auto,
                    VerticalScrollMode = ScrollMode.Disabled,
                });
            }
        }
        panel.Children.Add(_tools);
        panel.Children.Add(_model);
        _options = new Grid();
        _options.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        _options.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(0) });
        _options.Children.Add(_role);
        Grid.SetColumn(_account, 1);
        _options.Children.Add(_account);
        panel.Children.Add(_options);
        panel.Children.Add(_message);
        panel.Children.Add(_error);
        panel.Children.Add(_ring);

        _dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = "新建对话",
            Content = new ScrollViewer { Content = panel, VerticalScrollBarVisibility = ScrollBarVisibility.Auto },
            PrimaryButtonText = "开始对话",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
        };
        _dialog.PrimaryButtonClick += async (_, args) =>
        {
            var deferral = args.GetDeferral();
            try
            {
                // 失败时留在弹窗里显示原因
                if (!await TryStartAsync())
                {
                    args.Cancel = true;
                }
            }
            finally
            {
                deferral.Complete();
            }
        };
        _folder.TextChanged += (_, _) => { RefreshRoles(); UpdateReadiness(); };
        _tools.SelectionChanged += (_, _) => { RefreshModels(); RefreshAccounts(); RefreshRoles(); UpdateReadiness(); };
        _account.SelectionChanged += (_, _) =>
        {
            if (!_refreshingAccounts && _account.SelectedItem is ComboBoxItem item)
            {
                if (SelectedTool == SessionTool.Claude)
                {
                    _pickedClaudeAccount = item.Tag as string;
                }
                else
                {
                    _pickedAgyAccount = item.Tag as string;
                }
            }
            UpdateReadiness();
        };
        RefreshModels();
        RefreshAccounts();
        RefreshRoles();
        _dialog.Opened += (_, _) =>
        {
            App.Services.EnvironmentChanged += OnEnvironmentChanged;
            if (App.Services.LastEnvironment is null)
            {
                _ = App.Services.RefreshEnvironmentAsync();
            }
            (preset is null && _folder.Text.Length == 0 ? (Control)_folder : _message).Focus(FocusState.Programmatic);
        };
        _dialog.Closed += (_, _) => App.Services.EnvironmentChanged -= OnEnvironmentChanged;
        _error.IsOpen = false;
        UpdateReadiness();
    }

    /// <summary>弹出新建对话；返回新会话 id（取消为 null）。<paramref name="wantTools"/> 为 true 表示用户点了「去权限与工具」。</summary>
    public static async Task<(string? SessionId, bool WantTools)> ShowAsync(XamlRoot root, ElementTheme theme, Workspace? preset)
    {
        var dialog = new NewChatDialog(root, theme, preset);
        await Ui.ShowDialogAsync(dialog._dialog);
        return (dialog._sessionId, dialog._wantTools);
    }

    private SessionTool SelectedTool => _tools.SelectedIndex == 1 ? SessionTool.Agy : SessionTool.Claude;

    private string? SelectedAccount =>
        _account.Visibility == Visibility.Visible
            ? (_account.SelectedItem as ComboBoxItem)?.Tag as string
            : App.Services.DefaultAccountFor(SelectedTool);

    private Role? SelectedRole => (_role.SelectedItem as ComboBoxItem)?.Tag as Role;

    /// <summary>用户手选或手填的模型名；留空或选「默认（不指定）」返回 null（不传 --model）。</summary>
    private string? SelectedModel
    {
        get
        {
            var text = (_model.Text ?? "").Trim();
            return text.Length == 0 || string.Equals(text, DefaultModelLabel, StringComparison.Ordinal) ? null : text;
        }
    }

    /// <summary>切换工具时刷新常用模型候选列表，并复位回「默认（留空）」。</summary>
    private void RefreshModels()
    {
        var tool = SelectedTool;
        if (_modelTool == tool)
        {
            return;
        }
        _modelTool = tool;
        _model.Items.Clear();
        foreach (var preset in tool == SessionTool.Claude ? ClaudeModelPresets : AgyModelPresets)
        {
            _model.Items.Add(preset);
        }
        _model.SelectedIndex = -1;
        _model.Text = "";
    }

    /// <summary>按当前工具刷新账号下拉（多于一个账号时才显示）。</summary>
    private void RefreshAccounts()
    {
        var tool = SelectedTool;
        if (_accountTool == tool)
        {
            return;
        }
        _accountTool = tool;
        _refreshingAccounts = true;
        try
        {
            _account.Items.Clear();
            List<string?> accounts;
            string? picked;
            if (tool == SessionTool.Claude)
            {
                _account.Header = "Claude 账号";
                accounts = [null, .. App.Services.ClaudeAccounts.List()];
                picked = _pickedClaudeAccount;
            }
            else
            {
                _account.Header = "agy 账号";
                accounts = App.Services.AgyAccounts.List().Select(p => (string?)p.Name).ToList();
                picked = _pickedAgyAccount;
            }
            foreach (var name in accounts)
            {
                _account.Items.Add(new ComboBoxItem { Content = App.Services.AccountLabel(tool, name), Tag = name });
            }
            var show = accounts.Count > 1;
            _account.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
            _options.ColumnSpacing = show ? 12 : 0;
            _options.ColumnDefinitions[1].Width = show ? new GridLength(1, GridUnitType.Star) : new GridLength(0);
            Grid.SetColumnSpan(_role, show ? 1 : 2);
            if (accounts.Count > 0)
            {
                _account.SelectedIndex = Math.Max(0, accounts.IndexOf(picked));
            }
        }
        finally
        {
            _refreshingAccounts = false;
        }
    }

    /// <summary>可选角色随工具与目录变（项目专属的排前面）；已选的还在就保持选中。</summary>
    private void RefreshRoles()
    {
        var roles = App.Services.Roles?.ListFor(SelectedTool, _folder.Text.Trim()) ?? [];
        var key = string.Join('|', roles.Select(r => r.Id));
        if (_role.Items.Count > 0 && key == _roleKey)
        {
            return;
        }
        _roleKey = key;
        var selected = SelectedRole?.Id;
        _role.Items.Clear();
        _role.Items.Add(new ComboBoxItem { Content = "自由对话（不附带任何内容）" });
        foreach (var role in roles)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
            row.Children.Add(new Microsoft.UI.Xaml.Shapes.Ellipse { Width = 9, Height = 9, Fill = Services.WorkspaceBrushes.ForRole(role.Color), VerticalAlignment = VerticalAlignment.Center });
            row.Children.Add(new TextBlock { Text = role.Name });
            var item = new ComboBoxItem { Content = row, Tag = role };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(item, role.Name);
            if (role.Summary.Length > 0)
            {
                ToolTipService.SetToolTip(item, role.Summary);
            }
            _role.Items.Add(item);
        }
        _role.SelectedIndex = roles.ToList().FindIndex(r => r.Id == selected) + 1;
    }

    private void OnEnvironmentChanged(object? sender, EventArgs e) => _dialog.DispatcherQueue.TryEnqueue(UpdateReadiness);

    private void UpdateReadiness()
    {
        var missing = App.Services.MissingFor(SelectedTool, SelectedAccount);
        _ready.IsOpen = missing is not null;
        _ready.Message = missing ?? "";
        _dialog.IsPrimaryButtonEnabled = !_starting && missing is null && Directory.Exists(_folder.Text.Trim()) && App.Services.Hosting is not null;
    }

    private async void OnMessageKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Enter)
        {
            return;
        }
        var ctrl = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control)
            .HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        if (ctrl && _dialog.IsPrimaryButtonEnabled)
        {
            e.Handled = true;
            if (await TryStartAsync())
            {
                _dialog.Hide();
            }
        }
    }

    private async Task<bool> TryStartAsync()
    {
        var hosting = App.Services.Hosting;
        if (hosting is null || _sessionId is not null || _starting)
        {
            return _sessionId is not null;
        }
        _starting = true;
        _error.IsOpen = false;
        _ring.IsActive = true;
        _dialog.IsPrimaryButtonEnabled = false;
        var tool = SelectedTool;
        var cwd = _folder.Text.Trim();
        var message = _message.Text.Trim();
        var role = SelectedRole;
        var account = SelectedAccount;
        var model = SelectedModel;
        try
        {
            var session = await Task.Run(() => hosting.StartNew(tool, cwd, message.Length == 0 ? null : message,
                role: role, account: account, model: model));
            _sessionId = session.Id;
            return true;
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception or ArgumentException or InvalidDataException)
        {
            _error.Message = ex.Message;
            _error.IsOpen = true;
            return false;
        }
        finally
        {
            _starting = false;
            _ring.IsActive = false;
            UpdateReadiness();
        }
    }

    private async Task PickFolderAsync()
    {
        try
        {
            if (await Pickers.PickFolderAsync() is { } folder)
            {
                _folder.Text = folder;
            }
        }
        catch (InvalidOperationException ex)
        {
            _error.Title = "没打开选择框";
            _error.Message = ex.Message;
            _error.IsOpen = true;
        }
    }

    private static StackPanel Labeled(string glyph, string text)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        row.Children.Add(Ui.Icon(glyph, size: 14));
        row.Children.Add(new TextBlock { Text = text });
        return row;
    }
}
