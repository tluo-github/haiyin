using System.ComponentModel;
using Haiyin.Core.Models;
using Haiyin.Core.Skills;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.ApplicationModel.DataTransfer;

namespace Haiyin.App.Views;

/// <summary>
/// 点卡片弹出的配置窗：拖入 / 选择文件、填一句话或点快捷提示词、选 AI 与工作目录，
/// 「开始」后按卡片拼好开场白，在海印无黑框会话里启动处理。返回新会话 id（取消为 null）。
/// </summary>
internal sealed class CardLaunchDialog
{
    private readonly ActionCard _card;
    private readonly List<string> _files = [];
    private readonly StackPanel _fileChips = new() { Orientation = Orientation.Horizontal, Spacing = 6 };
    private readonly TextBox _input;
    private readonly RadioButtons _tools = new() { MaxColumns = 2 };
    private readonly TextBlock _folderText = new() { Style = Ui.Style("TertiaryCaptionStyle"), TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center };
    private readonly TextBlock _error = new() { Style = Ui.Style("CriticalTextStyle"), Visibility = Visibility.Collapsed };
    private string? _chosenFolder;

    private CardLaunchDialog(ActionCard card)
    {
        _card = card;
        _input = new TextBox
        {
            AcceptsReturn = true,
            TextWrapping = TextWrapping.Wrap,
            MinHeight = 80,
            MaxHeight = 200,
            Header = card.InputLabel ?? "要做什么（可不填）",
            PlaceholderText = card.PromptPlaceholder ?? "",
            Text = card.Prompt ?? "",
        };
        _tools.Items.Add("Claude Code");
        _tools.Items.Add("agy");
        // 卡片自己指定了工具就用它，否则用全局默认
        _tools.SelectedIndex = (SessionTools.TryParse(card.DefaultTool, out var tool) ? tool : App.Services.DefaultTool) == SessionTool.Agy ? 1 : 0;
    }

    public static async Task<string?> ShowAsync(XamlRoot root, ElementTheme theme, ActionCard card)
    {
        var dialog = new CardLaunchDialog(card);
        return await dialog.RunAsync(root, theme);
    }

    private SessionTool SelectedTool => _tools.SelectedIndex == 1 ? SessionTool.Agy : SessionTool.Claude;

    private async Task<string?> RunAsync(XamlRoot root, ElementTheme theme)
    {
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = _card.Name,
            Content = BuildContent(root),
            PrimaryButtonText = "开始",
            CloseButtonText = "取消",
            DefaultButton = ContentDialogButton.Primary,
        };
        dialog.Resources["ContentDialogMaxWidth"] = 640.0;
        string? sessionId = null;
        dialog.PrimaryButtonClick += async (_, e) =>
        {
            var deferral = e.GetDeferral();
            dialog.IsPrimaryButtonEnabled = false;
            _error.Visibility = Visibility.Collapsed;
            try
            {
                var (id, error) = await TryStartAsync();
                sessionId = id;
                if (sessionId is null)
                {
                    e.Cancel = true;
                    _error.Text = error;
                    _error.Visibility = Visibility.Visible;
                }
            }
            finally
            {
                dialog.IsPrimaryButtonEnabled = true;
                deferral.Complete();
            }
        };
        RefreshFolder();
        await Ui.ShowDialogAsync(dialog);
        return sessionId;
    }

    private ScrollViewer BuildContent(XamlRoot root)
    {
        var panel = new StackPanel { Spacing = 12, MinWidth = 520 };
        if (!string.IsNullOrWhiteSpace(_card.Summary))
        {
            panel.Children.Add(Ui.Text(_card.Summary, "SecondaryTextStyle"));
        }

        if (_card.AcceptsAnyFile)
        {
            var drop = new Border
            {
                Style = Ui.Style("MdCodeBorderStyle"),
                Padding = new Thickness(12),
                AllowDrop = true,
            };
            var dropContent = new StackPanel { Spacing = 8 };
            var head = new Grid { ColumnSpacing = 8 };
            head.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            head.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            head.Children.Add(Ui.Text(_card.NeedsFiles
                ? $"把文件拖到这里（{AcceptText()}）"
                : $"可拖入文件（{AcceptText()}，可不放）", "SecondaryTextStyle"));
            var pick = new Button { Content = "选择文件…" };
            pick.Click += async (_, _) => await PickFilesAsync();
            Grid.SetColumn(pick, 1);
            head.Children.Add(pick);
            dropContent.Children.Add(head);
            dropContent.Children.Add(_fileChips);
            drop.Child = dropContent;
            drop.DragOver += (_, e) =>
            {
                if (e.DataView.Contains(StandardDataFormats.StorageItems))
                {
                    e.AcceptedOperation = DataPackageOperation.Copy;
                    e.DragUIOverride.Caption = "交给这张卡片";
                }
            };
            drop.Drop += async (_, e) =>
            {
                if (!e.DataView.Contains(StandardDataFormats.StorageItems))
                {
                    return;
                }
                var deferral = e.GetDeferral();
                try
                {
                    AddFiles((await e.DataView.GetStorageItemsAsync()).Select(i => i.Path));
                }
                finally
                {
                    deferral.Complete();
                }
            };
            panel.Children.Add(drop);
        }

        panel.Children.Add(_input);
        if (_card.QuickPrompts is { Count: > 0 } quick)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            foreach (var q in quick)
            {
                var b = new Button { Content = q, Padding = new Thickness(10, 3, 10, 4) };
                b.Click += (_, _) => _input.Text = q;
                row.Children.Add(b);
            }
            panel.Children.Add(new ScrollViewer
            {
                Content = row,
                HorizontalScrollBarVisibility = ScrollBarVisibility.Auto,
                VerticalScrollBarVisibility = ScrollBarVisibility.Disabled,
                HorizontalScrollMode = ScrollMode.Auto,
                VerticalScrollMode = ScrollMode.Disabled,
            });
        }

        var toolHeader = Ui.Text("用哪个 AI");
        toolHeader.FontWeight = FontWeights.SemiBold;
        panel.Children.Add(toolHeader);
        panel.Children.Add(_tools);

        var folderRow = new Grid { ColumnSpacing = 8 };
        folderRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        folderRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        folderRow.Children.Add(_folderText);
        var change = new Button { Content = "更改工作目录…" };
        change.Click += async (_, _) => await PickFolderAsync();
        Grid.SetColumn(change, 1);
        folderRow.Children.Add(change);
        panel.Children.Add(folderRow);
        panel.Children.Add(_error);

        return new ScrollViewer { Content = panel, MaxHeight = 560, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private string AcceptText() =>
        _card.Accept is { } a && !a.Contains("*") ? string.Join(" / ", a.Select(x => x == "folder" ? "文件夹" : x)) : "任意文件或文件夹";

    private void AddFiles(IEnumerable<string> paths)
    {
        foreach (var p in paths.Where(p => !string.IsNullOrEmpty(p)))
        {
            if (!_files.Contains(p, StringComparer.OrdinalIgnoreCase))
            {
                _files.Add(p);
            }
        }
        _fileChips.Children.Clear();
        foreach (var file in _files)
        {
            var chip = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            chip.Children.Add(Ui.Icon(Directory.Exists(file) ? "\uE8B7" : "\uE8A5", size: 14));
            chip.Children.Add(new TextBlock { Text = Path.GetFileName(Path.TrimEndingDirectorySeparator(file)), MaxWidth = 200, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center });
            var current = file;
            chip.Children.Add(Ui.SubtleButton("\uE711", null, "移除", (_, _) =>
            {
                _files.Remove(current);
                AddFiles([]);
            }));
            var border = new Border { Style = Ui.Style("AttachmentChipStyle"), Child = chip };
            ToolTipService.SetToolTip(border, file);
            _fileChips.Children.Add(border);
        }
        RefreshFolder();
    }

    private async Task PickFilesAsync()
    {
        try
        {
            AddFiles(await Pickers.PickFilesAsync());
        }
        catch (InvalidOperationException ex)
        {
            ShowError(ex.Message);
        }
    }

    private async Task PickFolderAsync()
    {
        try
        {
            if (await Pickers.PickFolderAsync() is { } folder)
            {
                _chosenFolder = folder;
                RefreshFolder();
            }
        }
        catch (InvalidOperationException ex)
        {
            ShowError(ex.Message);
        }
    }

    private string WorkingDirectory => CardLaunch.ResolveWorkingDirectory(
        _card, _files, _chosenFolder, App.Services.UserProfile,
        Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments));

    private void ShowError(string message)
    {
        _error.Text = message;
        _error.Visibility = Visibility.Visible;
    }

    private void RefreshFolder() => _folderText.Text = "工作目录：" + WorkingDirectory;

    private async Task<(string? SessionId, string Error)> TryStartAsync()
    {
        if (App.Services.Hosting is not { } hosting)
        {
            return (null, "本地数据库不可用，无法启动会话。");
        }
        if (_card.NeedsFiles && _files.Count == 0)
        {
            return (null, "这张卡片需要先放入文件。");
        }
        if (_files.Count > 0 && _card.Accept is { Count: > 0 } && !_card.Accepts(_files))
        {
            return (null, $"有文件不在这张卡片支持的类型里（{AcceptText()}）。");
        }
        var tool = SelectedTool;
        var account = App.Services.DefaultAccountFor(tool);
        if (App.Services.MissingFor(tool, account) is { } missing)
        {
            return (null, $"{(tool == SessionTool.Claude ? "Claude Code" : "agy")} {missing}（在「设置 → 权限与工具」里处理）。");
        }
        var message = CardPrompt.Render(_card, _input.Text, _files);
        var input = _input.Text.Trim();
        var title = input.Length == 0 ? _card.Name : $"{_card.Name}：{input}";
        var cwd = WorkingDirectory;
        try
        {
            var session = await Task.Run(() => hosting.StartNew(tool, cwd, message.Length == 0 ? null : message, title, account: account));
            return (session.Id, "");
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception or ArgumentException or InvalidDataException)
        {
            return (null, ex.Message);
        }
    }
}
