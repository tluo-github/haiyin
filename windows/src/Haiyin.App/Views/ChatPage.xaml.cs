using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Transcripts;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Navigation;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics.Imaging;
using Windows.Storage;

namespace Haiyin.App.Views;

/// <summary>
/// 单会话对话页：内容只读会话 JSONL（增量），状态只看 hooks 写回的会话表；
/// 消息经托管的伪终端投递，会话没在跑时发消息会自动恢复。
/// 时间线按块（消息 / 工具胶囊 / 询问卡片）增量更新：块内容没变就保留原控件，卡片里的选择不会丢。
/// </summary>
public sealed partial class ChatPage : Page
{
    private sealed record BlockView(TimelineBlock Block, FrameworkElement Element, FrameworkElement? Footer, bool Interactive);

    private readonly DispatcherQueue _ui = DispatcherQueue.GetForCurrentThread();
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromMilliseconds(600) };
    private readonly List<BlockView> _views = [];
    private readonly HashSet<string> _expandedTools = new(StringComparer.Ordinal);
    private readonly List<Attachment> _attachments = [];
    private string _sessionId = "";
    private Session? _session;
    private TranscriptParser? _parser;
    private TranscriptTail? _tail;
    private bool _sending;

    public ChatPage()
    {
        InitializeComponent();
        NoticeBar.IsOpen = false;
        _timer.Tick += (_, _) => Tick();
        Unloaded += (_, _) =>
        {
            _timer.Stop();
            if (Hosting is { } h)
            {
                h.SessionChanged -= OnSessionChanged;
            }
        };
    }

    private static HostedSessionManager? Hosting => App.Services.Hosting;

    private bool IsRunning => Hosting?.IsRunning(_sessionId) == true;

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        _sessionId = e.Parameter as string ?? "";
        if (Hosting is { } h)
        {
            h.SessionChanged += OnSessionChanged;
        }
        Tick();
        _timer.Start();
        InputBox.Focus(FocusState.Programmatic);
    }

    private void OnSessionChanged(object? sender, string id)
    {
        if (id == _sessionId)
        {
            _ui.TryEnqueue(Tick);
        }
    }

    private void Tick()
    {
        _session = App.Services.Sessions?.Get(_sessionId);
        if (_session is null)
        {
            TitleText.Text = "会话不存在";
            SendButton.IsEnabled = false;
            return;
        }
        RenderHeader(_session);
        ReadTranscript(_session);
        RenderActivity(_session);
    }

    // ---------------- 顶部 ----------------

    private void RenderHeader(Session s)
    {
        TitleText.Text = string.IsNullOrWhiteSpace(s.Title) ? "新对话" : s.Title;
        var running = IsRunning;
        var (text, kind) = StatusText(s.Status, running);
        WorkingPillText.Text = WaitingPillText.Text = OnlinePillText.Text = ErrorPillText.Text = OfflinePillText.Text = text;
        WorkingPill.Visibility = kind == "working" ? Visibility.Visible : Visibility.Collapsed;
        WaitingPill.Visibility = kind == "waiting" ? Visibility.Visible : Visibility.Collapsed;
        OnlinePill.Visibility = kind == "online" ? Visibility.Visible : Visibility.Collapsed;
        ErrorPill.Visibility = kind == "error" ? Visibility.Visible : Visibility.Collapsed;
        OfflinePill.Visibility = kind == "offline" ? Visibility.Visible : Visibility.Collapsed;
        MetaText.Text = $"{(s.Tool == SessionTool.Claude ? "Claude Code" : "agy")} · {s.Cwd}";

        InterruptButton.IsEnabled = running;
        StopButton.IsEnabled = running;
        OutputButton.IsEnabled = running;
        SendButton.IsEnabled = Hosting is not null && !_sending;
        InputBox.PlaceholderText = running && s.Status == SessionStatus.Waiting && PendingQuestion() is not null
            ? "AI 正在等你回答上方询问：可直接点选提交，或在这里写下你的回答"
            : "输入消息：Enter 发送，Shift + Enter 换行；可粘贴截图、拖入文件或文件夹";
    }

    internal static (string Text, string Kind) StatusText(string status, bool running) => running ? status switch
    {
        SessionStatus.Working => ("工作中", "working"),
        SessionStatus.Waiting => ("等你确认", "waiting"),
        SessionStatus.Error => ("出错了", "error"),
        SessionStatus.Done => ("已回复", "online"),
        _ => ("在线 · 空闲", "online"),
    } : ("未运行 · 发消息会自动恢复", "offline");

    // ---------------- 「正在做什么」条 ----------------

    private void RenderActivity(Session s)
    {
        var running = IsRunning;
        if (!running || s.Status is not (SessionStatus.Working or SessionStatus.Waiting))
        {
            ActivityBar.Visibility = Visibility.Collapsed;
            ActivityRing.IsActive = false;
            return;
        }
        ActivityBar.Visibility = Visibility.Visible;
        var hook = Hosting?.LatestHook(_sessionId);
        if (s.Status == SessionStatus.Waiting)
        {
            ActivityRing.IsActive = false;
            ActivityRing.Visibility = Visibility.Collapsed;
            ActivityWaitIcon.Visibility = Visibility.Visible;
            ActivityText.Text = PendingQuestion() is not null
                ? "AI 在等你回答上方的询问"
                : $"AI 在等你确认：{hook?.WaitingDetail ?? hook?.Detail ?? "请在终端里处理"}";
            ActivityStats.Text = "";
            return;
        }
        ActivityRing.Visibility = Visibility.Visible;
        ActivityRing.IsActive = true;
        ActivityWaitIcon.Visibility = Visibility.Collapsed;
        ActivityText.Text = "正在：" + (hook?.Event is "PreToolUse" or "PostToolUse" && hook.Detail is { } d ? d : "思考中…");
        var stats = new List<string>();
        if (_parser?.TurnStartedAt is { } started && DateTimeOffset.Now - started is { TotalHours: < 24 } elapsed && elapsed > TimeSpan.Zero)
        {
            stats.Add($"已 {(int)elapsed.TotalMinutes}:{elapsed.Seconds:00}");
        }
        if (_parser?.TurnOutputTokens is > 0 and var tokens)
        {
            stats.Add($"输出 {tokens.ToString("N0", CultureInfo.CurrentCulture)} token");
        }
        ActivityStats.Text = string.Join(" · ", stats);
    }

    // ---------------- 时间线 ----------------

    private const double ReadingColumnMaxWidth = 920;

    /// <summary>阅读列居中、最宽 920：宽度按可视区实时计算（留出内边距和滚动条）。</summary>
    private void OnScrollerSizeChanged(object sender, SizeChangedEventArgs e)
    {
        var available = e.NewSize.Width - Scroller.Padding.Left - Scroller.Padding.Right - 16;
        ReadingColumn.Width = Math.Max(200, Math.Min(ReadingColumnMaxWidth, available));
    }

    private void ReadTranscript(Session s)
    {
        var path = TranscriptLocator.Resolve(s, App.Services.UserProfile);
        if (path is null)
        {
            return;
        }
        if (_tail is null || !string.Equals(_tail.Path, path, StringComparison.OrdinalIgnoreCase))
        {
            _tail = new TranscriptTail(path);
            _parser = new TranscriptParser(s.Tool);
            ClearTimeline();
        }

        IReadOnlyList<string> lines;
        try
        {
            lines = _tail.ReadNewLines();
        }
        catch (IOException)
        {
            return;
        }
        if (_tail.WasReset)
        {
            _parser!.Reset();
            ClearTimeline();
        }
        if (lines.Count > 0)
        {
            _parser!.Feed(lines);
        }
        SyncTimeline(lines.Count > 0);
    }

    private void ClearTimeline()
    {
        _views.Clear();
        TimelineStack.Children.Clear();
    }

    /// <summary>按块比对：没变的保留，变了的替换，新增的追加；询问卡片在「能否作答」变化时也重建。</summary>
    private void SyncTimeline(bool hasNewLines)
    {
        if (_parser is null)
        {
            return;
        }
        var blocks = TimelineBlocks.Build(_parser.Items);
        var pending = PendingQuestion(blocks);
        var interactive = IsRunning;
        var atBottom = Scroller.VerticalOffset >= Scroller.ScrollableHeight - 60;
        var changed = false;

        for (var i = 0; i < blocks.Count; i++)
        {
            var block = blocks[i];
            var wantInteractive = block.Kind == TimelineBlockKind.Question && ReferenceEquals(block.First, pending) && interactive;
            if (i < _views.Count && _views[i].Block.SameAs(block) && _views[i].Interactive == wantInteractive)
            {
                continue;
            }
            var view = BuildBlock(block, wantInteractive);
            if (i < _views.Count)
            {
                _views[i] = view;
                TimelineStack.Children[i] = view.Element;
            }
            else
            {
                _views.Add(view);
                TimelineStack.Children.Add(view.Element);
            }
            changed = true;
        }
        while (_views.Count > blocks.Count)
        {
            _views.RemoveAt(_views.Count - 1);
            TimelineStack.Children.RemoveAt(TimelineStack.Children.Count - 1);
            changed = true;
        }

        // 最后一条消息的复制 / 时间常显，其余悬停才显示。
        var lastMessage = _views.FindLastIndex(v => v.Footer is not null);
        for (var i = 0; i < _views.Count; i++)
        {
            if (_views[i].Footer is { } footer)
            {
                footer.Tag = i == lastMessage;
                footer.Opacity = i == lastMessage ? 1 : 0;
            }
        }

        EmptyText.Visibility = _views.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        if ((changed || hasNewLines) && atBottom)
        {
            _ui.TryEnqueue(DispatcherQueuePriority.Low, () => Scroller.ChangeView(null, Scroller.ScrollableHeight, null, disableAnimation: true));
        }
    }

    private TranscriptItem? PendingQuestion() =>
        _parser is null ? null : PendingQuestion(TimelineBlocks.Build(_parser.Items));

    /// <summary>最新一条还没回答的询问（只认最后一张询问卡片）。</summary>
    private static TranscriptItem? PendingQuestion(IReadOnlyList<TimelineBlock> blocks) =>
        blocks.LastOrDefault(b => b.Kind == TimelineBlockKind.Question)?.First is { Question.IsResolved: false } q ? q : null;

    private BlockView BuildBlock(TimelineBlock block, bool interactive)
    {
        switch (block.Kind)
        {
            case TimelineBlockKind.User:
            {
                var item = block.First;
                var bubble = new Border
                {
                    Style = Ui.Style("UserBubbleStyle"),
                    MaxWidth = 680,
                    HorizontalAlignment = HorizontalAlignment.Right,
                    Child = MarkdownView.Render(item.Text, onAccent: true),
                };
                return Message(block, bubble, item, HorizontalAlignment.Right);
            }
            case TimelineBlockKind.Reply:
            {
                var item = block.First;
                var card = new Border { Style = Ui.Style("ReplyCardStyle"), Child = MarkdownView.Render(item.Text) };
                return Message(block, card, item, HorizontalAlignment.Left);
            }
            case TimelineBlockKind.Question:
            {
                var item = block.First;
                var card = new QuestionCard(
                    item.Question!,
                    interactive ? answer => SubmitAnswerAsync(answer, item.ToolCallId) : null,
                    () => OnOpenTerminalClick(this, new RoutedEventArgs()),
                    item.Question!.IsResolved ? null : "会话没在运行：直接在下面发消息说明你的选择即可");
                return new BlockView(block, card, null, interactive);
            }
            default:
                return new BlockView(block, ToolCapsule(block), null, false);
        }
    }

    /// <summary>消息块：正文 + 图片缩略图 + 悬停显示的时间与复制。</summary>
    private BlockView Message(TimelineBlock block, FrameworkElement body, TranscriptItem item, HorizontalAlignment align)
    {
        var stack = new StackPanel { Spacing = 4, HorizontalAlignment = align == HorizontalAlignment.Right ? HorizontalAlignment.Right : HorizontalAlignment.Stretch };
        stack.Children.Add(body);
        if (Thumbnails(item.Text, align) is { } thumbs)
        {
            stack.Children.Add(thumbs);
        }

        var footer = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 2, HorizontalAlignment = align, Opacity = 0 };
        if (item.Timestamp is { } ts)
        {
            footer.Children.Add(new TextBlock
            {
                Text = ts.ToLocalTime().ToString("MM-dd HH:mm", CultureInfo.CurrentCulture),
                Style = Ui.Style("TertiaryCaptionStyle"),
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(4, 0, 4, 0),
            });
        }
        footer.Children.Add(Ui.SubtleButton("\uE8C8", "复制", "复制这条消息", (_, _) => Ui.CopyText(item.Text)));
        stack.Children.Add(footer);

        var host = new Grid { Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        host.Children.Add(stack);
        host.PointerEntered += (_, _) => footer.Opacity = 1;
        host.PointerExited += (_, _) => footer.Opacity = footer.Tag is true ? 1 : 0;
        return new BlockView(block, host, footer, false);
    }

    /// <summary>连续工具调用折叠成一个胶囊，展开可看每一步的命令 / 文件路径。</summary>
    private Expander ToolCapsule(TimelineBlock block)
    {
        var key = block.First.ToolCallId ?? $"{block.First.ToolName}-{block.First.Timestamp:O}";
        var anyPending = block.Items.Any(t => t.ToolStatus == ToolCallStatus.Pending);
        var anyFailed = block.Items.Any(t => t.ToolStatus == ToolCallStatus.Failed);

        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        header.Children.Add(StatusGlyph(anyPending ? ToolCallStatus.Pending : anyFailed ? ToolCallStatus.Failed : ToolCallStatus.Ok));
        header.Children.Add(new TextBlock
        {
            Text = $"{block.Items.Count} 个步骤 · {TimelineBlocks.Summary(block.Items)}",
            Style = Ui.Style("SecondaryTextStyle"),
            FontSize = 12.5,
            VerticalAlignment = VerticalAlignment.Center,
        });
        header.Children.Add(new TextBlock
        {
            Text = block.Items[^1].Text,
            Style = Ui.Style("TertiaryCaptionStyle"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            TextWrapping = TextWrapping.NoWrap,
            MaxWidth = 420,
            VerticalAlignment = VerticalAlignment.Center,
        });

        var list = new StackPanel { Spacing = 8 };
        foreach (var tool in block.Items)
        {
            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(16) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.Children.Add(StatusGlyph(tool.ToolStatus));
            var text = new StackPanel { Spacing = 2 };
            text.Children.Add(new TextBlock { Text = tool.Text, FontSize = 12.5, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true });
            if (tool.Detail is { } detail && detail != tool.Text)
            {
                text.Children.Add(new TextBlock
                {
                    Text = detail,
                    FontFamily = Ui.Mono,
                    FontSize = 12,
                    Style = Ui.Style("SecondaryTextStyle"),
                    IsTextSelectionEnabled = true,
                });
            }
            Grid.SetColumn(text, 1);
            row.Children.Add(text);
            list.Children.Add(row);
        }

        var expander = new Expander
        {
            Header = header,
            Content = list,
            IsExpanded = _expandedTools.Contains(key),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
        };
        expander.Expanding += (_, _) => _expandedTools.Add(key);
        expander.Collapsed += (_, _) => _expandedTools.Remove(key);
        return expander;
    }

    private static FrameworkElement StatusGlyph(ToolCallStatus status) => status switch
    {
        ToolCallStatus.Pending => new ProgressRing { IsActive = true, Width = 12, Height = 12, VerticalAlignment = VerticalAlignment.Center },
        ToolCallStatus.Failed => Ui.Icon("\uE711", "CriticalIconStyle", 12),
        _ => Ui.Icon("\uE73E", "SuccessIconStyle", 12),
    };

    // ---------------- 图片缩略图与大图预览 ----------------

    private StackPanel? Thumbnails(string text, HorizontalAlignment align)
    {
        var paths = Attachments.ExtractImagePaths(text).Where(File.Exists).Take(6).ToList();
        if (paths.Count == 0)
        {
            return null;
        }
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, HorizontalAlignment = align };
        foreach (var path in paths)
        {
            var image = new Image { Height = 96, Stretch = Microsoft.UI.Xaml.Media.Stretch.Uniform };
            _ = LoadImageAsync(image, path, 192);
            var button = new Button { Content = image, Padding = new Thickness(2), Style = Ui.Style("SubtleButtonStyle") };
            ToolTipService.SetToolTip(button, path);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, "预览图片 " + Path.GetFileName(path));
            button.Click += async (_, _) => await PreviewImageAsync(path);
            row.Children.Add(button);
        }
        return row;
    }

    private static async Task LoadImageAsync(Image target, string path, int decodeHeight)
    {
        try
        {
            var bitmap = new BitmapImage { DecodePixelHeight = decodeHeight };
            await using var stream = File.OpenRead(path);
            await bitmap.SetSourceAsync(stream.AsRandomAccessStream());
            target.Source = bitmap;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException)
        {
            // 图片读不了就不显示缩略图。
        }
    }

    private async Task PreviewImageAsync(string path)
    {
        var image = new Image { Stretch = Microsoft.UI.Xaml.Media.Stretch.Uniform, MaxHeight = 620, MaxWidth = 860 };
        await LoadImageAsync(image, path, 0);
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = Path.GetFileName(path),
            Content = image,
            PrimaryButtonText = "用默认程序打开",
            CloseButtonText = "关闭",
            DefaultButton = ContentDialogButton.Close,
        };
        dialog.Resources["ContentDialogMaxWidth"] = 960.0;
        if (await Ui.ShowDialogAsync(dialog) == ContentDialogResult.Primary)
        {
            using var _ = Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
        }
    }

    // ---------------- 附件：拖入、粘贴 ----------------

    private void OnDragOver(object sender, DragEventArgs e)
    {
        if (e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = DataPackageOperation.Copy;
            e.DragUIOverride.Caption = "添加为附件";
        }
    }

    private async void OnDrop(object sender, DragEventArgs e)
    {
        if (!e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            return;
        }
        var deferral = e.GetDeferral();
        try
        {
            AddAttachments(await e.DataView.GetStorageItemsAsync());
        }
        finally
        {
            deferral.Complete();
        }
    }

    private async void OnInputPaste(object sender, TextControlPasteEventArgs e)
    {
        var data = Clipboard.GetContent();
        if (data.Contains(StandardDataFormats.StorageItems))
        {
            e.Handled = true;
            AddAttachments(await data.GetStorageItemsAsync());
        }
        else if (data.Contains(StandardDataFormats.Bitmap) && !data.Contains(StandardDataFormats.Text))
        {
            e.Handled = true;
            try
            {
                AddAttachment(await SaveClipboardImageAsync(data));
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException)
            {
                ShowNotice(InfoBarSeverity.Error, "截图没粘贴上", ex.Message);
            }
        }
    }

    /// <summary>剪贴板截图存成 PNG 到 <c>~/.haiyin/state/sends/images/</c>，发送时把路径交给 CLI 读取。</summary>
    private static async Task<string> SaveClipboardImageAsync(DataPackageView data)
    {
        var reference = await data.GetBitmapAsync();
        using var input = await reference.OpenReadAsync();
        var decoder = await BitmapDecoder.CreateAsync(input);
        using var bitmap = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);
        var dir = App.Services.Paths.SendImages;
        Directory.CreateDirectory(dir);
        var path = Path.Combine(dir, Attachments.PastedImageFileName(DateTimeOffset.Now));
        await using (var file = File.Create(path))
        {
            var encoder = await BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, file.AsRandomAccessStream());
            encoder.SetSoftwareBitmap(bitmap);
            await encoder.FlushAsync();
        }
        return path;
    }

    private void AddAttachments(IReadOnlyList<IStorageItem> items)
    {
        foreach (var item in items)
        {
            if (!string.IsNullOrEmpty(item.Path))
            {
                AddAttachment(item.Path);
            }
        }
    }

    private void AddAttachment(string path)
    {
        if (_attachments.Any(a => string.Equals(a.Path, path, StringComparison.OrdinalIgnoreCase)))
        {
            return;
        }
        _attachments.Add(Attachments.Classify(path));
        RenderAttachments();
        InputBox.Focus(FocusState.Programmatic);
    }

    private void RenderAttachments()
    {
        AttachmentsPanel.Children.Clear();
        foreach (var attachment in _attachments)
        {
            var chip = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            if (attachment.Kind == AttachmentKind.Image)
            {
                var image = new Image { Width = 32, Height = 32, Stretch = Microsoft.UI.Xaml.Media.Stretch.UniformToFill };
                _ = LoadImageAsync(image, attachment.Path, 64);
                chip.Children.Add(image);
            }
            else
            {
                chip.Children.Add(Ui.Icon(attachment.Kind == AttachmentKind.Folder ? "\uE8B7" : "\uE8A5", size: 16));
            }
            chip.Children.Add(new TextBlock
            {
                Text = attachment.Name,
                MaxWidth = 180,
                TextTrimming = TextTrimming.CharacterEllipsis,
                VerticalAlignment = VerticalAlignment.Center,
                FontSize = 12.5,
            });
            var remove = Ui.SubtleButton("\uE711", null, "移除这个附件", (_, _) =>
            {
                _attachments.Remove(attachment);
                RenderAttachments();
            });
            chip.Children.Add(remove);
            var border = new Border { Style = Ui.Style("AttachmentChipStyle"), Child = chip };
            ToolTipService.SetToolTip(border, attachment.Path);
            AttachmentsPanel.Children.Add(border);
        }
        AttachmentsPanel.Visibility = _attachments.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    // ---------------- 发送与作答 ----------------

    private void OnInputPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Enter)
        {
            return;
        }
        var shift = InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Shift)
            .HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        if (!shift)
        {
            e.Handled = true;
            _ = SendAsync();
        }
    }

    private void OnSendClick(object sender, RoutedEventArgs e) => _ = SendAsync();

    /// <summary>发送：正文 + 附件路径；AI 正在等询问回答时走「先取消终端弹窗再投递」。</summary>
    private async Task SendAsync()
    {
        var message = Attachments.BuildMessage(InputBox.Text, _attachments);
        if (message.Length == 0 || Hosting is null || _sending)
        {
            return;
        }
        _sending = true;
        SendButton.IsEnabled = false;
        try
        {
            if (IsRunning && _session?.Status == SessionStatus.Waiting && PendingQuestion() is { } pending)
            {
                await Hosting.AnswerQuestionAsync(_sessionId, message, pending.ToolCallId);
            }
            else
            {
                Hosting.Send(_sessionId, message);
            }
            InputBox.Text = "";
            _attachments.Clear();
            RenderAttachments();
            NoticeBar.IsOpen = false;
            App.MainWindow?.RefreshSidebar();
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception or ArgumentException or InvalidDataException)
        {
            ShowNotice(InfoBarSeverity.Error, "没发出去", ex.Message);
        }
        finally
        {
            _sending = false;
            Tick();
        }
    }

    /// <summary>询问卡片提交：先按 Esc 取消终端里的询问弹窗，确认后投递整理好的回答；失败抛给卡片显示。</summary>
    private async Task SubmitAnswerAsync(string answer, string? callId)
    {
        if (Hosting is null)
        {
            throw new InvalidOperationException("托管服务不可用");
        }
        await Hosting.AnswerQuestionAsync(_sessionId, answer, callId);
        Tick();
    }

    // ---------------- 顶部按钮 ----------------

    private void OnInterruptClick(object sender, RoutedEventArgs e) => Hosting?.Interrupt(_sessionId);

    private async void OnStopClick(object sender, RoutedEventArgs e)
    {
        if (!await ConfirmStopIfBusyAsync())
        {
            return;
        }
        Hosting?.Stop(_sessionId);
        App.MainWindow?.RefreshSidebar();
        Tick();
    }

    /// <summary>AI 还在处理时结束进程会中断这一轮，先确认。</summary>
    private async Task<bool> ConfirmStopIfBusyAsync()
    {
        if (_session?.Status is not (SessionStatus.Working or SessionStatus.Waiting) || !IsRunning)
        {
            return true;
        }
        var confirm = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = "AI 还在处理中",
            Content = "现在结束会中断这一轮任务（之后发消息能恢复会话，但这一轮不会接着做）。确定结束吗？",
            PrimaryButtonText = "结束",
            CloseButtonText = "再等等",
            DefaultButton = ContentDialogButton.Close,
        };
        return await Ui.ShowDialogAsync(confirm) == ContentDialogResult.Primary;
    }

    /// <summary>排错兜底：结束后台进程，在 Windows Terminal 里恢复同一会话（同一会话不能两边同时开）。</summary>
    private async void OnOpenTerminalClick(object sender, RoutedEventArgs e)
    {
        if (_session is null || !await ConfirmStopIfBusyAsync())
        {
            return;
        }
        var exe = _session.Tool == SessionTool.Claude ? App.Services.CliEnvironment.FindClaude() : App.Services.CliEnvironment.FindAgy();
        if (exe is null)
        {
            ShowNotice(InfoBarSeverity.Error, "没找到 CLI", "请先在「设置 → 权限与工具」里安装。");
            return;
        }
        Hosting?.Stop(_sessionId);
        try
        {
            var psi = new ProcessStartInfo("wt.exe") { UseShellExecute = false };
            foreach (var arg in LaunchPlanner.WindowsTerminalArguments(_session.Tool, exe, _session.Cwd, _session.CliSessionId))
            {
                psi.ArgumentList.Add(arg);
            }
            using var _ = Process.Start(psi);
            ShowNotice(InfoBarSeverity.Informational, "已在终端打开", "在终端里处理完后关掉它，回到这里发消息会自动恢复后台会话。");
        }
        catch (Win32Exception ex)
        {
            ShowNotice(InfoBarSeverity.Error, "没能打开 Windows Terminal", ex.Message);
        }
        App.MainWindow?.RefreshSidebar();
        Tick();
    }

    private async void OnShowOutputClick(object sender, RoutedEventArgs e)
    {
        var text = Hosting?.RecentOutput(_sessionId) ?? "";
        var dialog = new ContentDialog
        {
            XamlRoot = XamlRoot,
            RequestedTheme = ActualTheme,
            Title = "后台终端最近输出（仅供排错）",
            Content = new ScrollViewer
            {
                MaxHeight = 480,
                Content = new TextBlock
                {
                    Text = string.IsNullOrWhiteSpace(text) ? "（暂无输出）" : text,
                    FontFamily = Ui.Mono,
                    FontSize = 12,
                    TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true,
                },
            },
            CloseButtonText = "关闭",
        };
        await Ui.ShowDialogAsync(dialog);
    }

    private void ShowNotice(InfoBarSeverity severity, string title, string message)
    {
        NoticeBar.Severity = severity;
        NoticeBar.Title = title;
        NoticeBar.Message = message;
        NoticeBar.IsOpen = true;
    }
}
