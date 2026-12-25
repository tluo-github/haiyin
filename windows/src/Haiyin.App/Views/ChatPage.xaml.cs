using System.ComponentModel;
using System.Diagnostics;
using System.Globalization;
using Haiyin.App.Services;
using Haiyin.Core.Hosting;
using Haiyin.Core.Markdown;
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
    private TranscriptPager? _pager;
    // 从文件更早位置翻出来的条目（显示在实时解析的尾部之前）
    private readonly List<TranscriptItem> _olderItems = [];
    // 翻出来的各页里还没找到调用的工具结果，留给更早的页回填
    private readonly Dictionary<string, OrphanToolResult> _olderResults = new(StringComparer.Ordinal);
    // 已展开的长消息（按块键记，轮询刷新不重置）
    private readonly HashSet<string> _expandedMessages = new(StringComparer.Ordinal);
    private bool _sending;
    // 最近一次解析出的块（只在有新行或重置时重算）；尾部窗口起点（-1 = 还没定）
    private IReadOnlyList<TimelineBlock> _blocks = [];
    private int _windowStart = -1;
    private bool? _lastInteractive;
    private bool? _lastWorking;
    private string? _lastPaneKey;
    private readonly WallpaperLayer _wallpaper;
    private bool _wallpaperOn;
    // 「正在做什么」条：只在工作中每秒走一次；离开页面后不再启动
    private readonly DispatcherTimer _workingTimer = new() { Interval = TimeSpan.FromSeconds(1) };
    private WorkingActivity? _activity;
    private bool _left;
    // 步骤清单
    // 整份会话文件的概览（后台读取，右栏与步骤条共用）
    private SessionStatsSnapshot? _stats;
    private bool _statsReading;
    private bool _statsDirty;
    private SessionStepPlan? _shownSteps;
    private bool _stepsExpanded;
    // 贴底 / 离底与「↓ 新消息」；追底窗口：新内容刚排版的一小段时间里高度再变也跟到底
    private readonly TimelinePinState _pin = new();
    private DateTimeOffset _followUntil;
    // 打断：上次发送时间、「已发送打断…」显示到什么时候、输入法组字
    private DateTimeOffset? _lastInterrupt;
    private DateTimeOffset _interruptNoticeUntil;
    private bool _composing;
    private DateTimeOffset _composingEndedAt;
    private UIElement? _keyRoot;

    public ChatPage()
    {
        InitializeComponent();
        NoticeBar.IsOpen = false;
        _wallpaper = new WallpaperLayer(RootGrid, welcome: false);
        Loaded += (_, _) => App.Services.WallpaperChanged += OnWallpaperChanged;
        _timer.Tick += (_, _) => Tick();
        _workingTimer.Tick += (_, _) => RenderElapsed();
        InputBox.TextChanged += (_, _) =>
        {
            SaveDraft();
            UpdateSendButton();
        };
        InputBox.TextCompositionStarted += (_, _) => _composing = true;
        InputBox.TextCompositionEnded += (_, _) =>
        {
            _composing = false;
            _composingEndedAt = DateTimeOffset.Now;
        };
        // 挂在窗口内容根上：焦点在输入框、阅读区或左栏都能按 Esc 打断；离开页面即摘掉
        Loaded += (_, _) =>
        {
            _keyRoot = XamlRoot?.Content;
            if (_keyRoot is not null)
            {
                _keyRoot.PreviewKeyDown += OnRootPreviewKeyDown;
            }
        };
        Unloaded += (_, _) =>
        {
            App.Services.WallpaperChanged -= OnWallpaperChanged;
            if (_keyRoot is not null)
            {
                _keyRoot.PreviewKeyDown -= OnRootPreviewKeyDown;
                _keyRoot = null;
            }
            SaveDraft();
            _left = true;
            _timer.Stop();
            _workingTimer.Stop();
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
        RestoreDraft();
        ApplyWallpaper();
        Tick();
        _timer.Start();
        InputBox.Focus(FocusState.Programmatic);
    }

    // ---------------- 背景图（W14） ----------------

    private void OnWallpaperChanged(object? sender, EventArgs e) => ApplyWallpaper();

    /// <summary>按设置铺背景图；开关变化时给顶部 / 输入区垫底板，并重建时间线换成半透明卡片。</summary>
    private void ApplyWallpaper()
    {
        var on = _wallpaper.Apply();
        if (on == _wallpaperOn)
        {
            return;
        }
        _wallpaperOn = on;
        HeaderPlate.Style = Ui.Style(on ? "WallpaperPlateStyle" : "HeaderBarStyle");
        HeaderPlate.Margin = on ? new Thickness(12, 8, 12, 4) : new Thickness(0);
        // 输入卡片自己不透明，只给它上方的状态行垫底板
        ActivityPlate.Style = on ? Ui.Style("WallpaperPlateStyle") : null;
        StatusPlate.Style = on ? Ui.Style("WallpaperPlateStyle") : null;
        if (!on)
        {
            StatusPlate.ClearValue(Border.BackgroundProperty);
            ActivityPlate.ClearValue(Border.BackgroundProperty);
        }
        // 已渲染的块按新样式重建（保留窗口起点与已解析内容）
        _views.Clear();
        TimelineStack.Children.Clear();
        _lastInteractive = null;
        if (_parser is not null)
        {
            SyncTimeline(false);
        }
    }

    /// <summary>有背景图时给元素垫一块半透明底板。</summary>
    private FrameworkElement Plate(FrameworkElement element, Thickness? padding = null) =>
        _wallpaperOn ? new Border { Style = Ui.Style("WallpaperPlateStyle"), Padding = padding ?? new Thickness(0), Child = element } : element;

    // ---------------- 草稿（切会话不丢） ----------------

    private bool _restoring;

    private void RestoreDraft()
    {
        if (DraftStore.Load(_sessionId) is not { } draft)
        {
            return;
        }
        _restoring = true;
        InputBox.Text = draft.Text;
        InputBox.SelectionStart = draft.Text.Length;
        _attachments.Clear();
        _attachments.AddRange(draft.Attachments.Where(a => File.Exists(a.Path) || Directory.Exists(a.Path)));
        RenderAttachments();
        _restoring = false;
    }

    private void SaveDraft()
    {
        if (!_restoring)
        {
            DraftStore.Save(_sessionId, InputBox.Text, _attachments);
        }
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
        // 离开页面后还排在队列里的刷新：不处理，免得又把计时器开起来
        if (_left)
        {
            return;
        }
        _session = App.Services.Sessions?.Get(_sessionId);
        if (_session is null)
        {
            TitleText.Text = "会话不存在";
            SendButton.IsEnabled = false;
            return;
        }
        RenderHeader(_session);
        ReadTranscript(_session);
        RenderQueued(_session);
        RenderActivity(_session);
        ReportPane();
    }

    private string _queuedKey = "";

    /// <summary>排队中的消息：压淡显示在时间线末尾，AI 读到后由时间线里的正式消息接替。</summary>
    private void RenderQueued(Session s)
    {
        // CLI 还在启动时，首条消息也先显示出来，免得看着像没发出去
        var opening = Hosting?.OpeningMessage(_sessionId);
        List<(string Text, string Note)> queued;
        if (opening is not null)
        {
            queued = [(opening, "正在启动 AI · 就绪后马上送达")];
        }
        else if (IsRunning && s.Status == SessionStatus.Working)
        {
            var items = s.Tool == SessionTool.Agy
                ? TranscriptParser.UnmatchedPending(Hosting?.PendingInputs(_sessionId) ?? [], AllItems())
                : (_parser?.Queued ?? []);
            queued = items.Select(q => (q.Text, "排队中 · AI 做完手上这一步就会读到")).ToList();
        }
        else if (IsRunning && Hosting?.ActivePendingSend(_sessionId) is { } pending
            && TranscriptParser.UnmatchedPending([new QueuedMessage(pending.Text, pending.SentAt)], AllItems()).Count > 0)
        {
            var note = pending.Status == DeliveryStatus.Unconfirmed
                ? "暂未收到送达回执 · 可重发或点「在终端打开」查看"
                : "正在确认送达…";
            queued = [(pending.Text, note)];
        }
        else
        {
            queued = [];
        }
        var key = string.Join('\u001f', queued.Select(q => q.Note + q.Text));
        EmptyText.Visibility = _views.Count == 0 && queued.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        if (key == _queuedKey)
        {
            return;
        }
        _queuedKey = key;
        QueuedStack.Children.Clear();
        foreach (var q in queued)
        {
            var (body, files) = Attachments.SplitMessage(q.Text);
            var item = new StackPanel { Spacing = 4, HorizontalAlignment = HorizontalAlignment.Right };
            if (body.Length > 0)
            {
                item.Children.Add(UserBubble(MarkdownView.Render(MarkdownFold.Message(body).Preview, onAccent: true)));
            }
            if (AttachmentRow(files) is { } row)
            {
                item.Children.Add(row);
            }
            item.Opacity = 0.65;
            QueuedStack.Children.Add(item);
            QueuedStack.Children.Add(new TextBlock
            {
                Text = q.Note,
                Style = Ui.Style("TertiaryCaptionStyle"),
                HorizontalAlignment = HorizontalAlignment.Right,
                Margin = new Thickness(0, 0, 4, 0),
            });
        }
        QueuedStack.Visibility = queued.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        if (_pin.OnTailChanged(isMessage: queued.Count > 0))
        {
            FollowTail();
        }
        UpdateNewMessageButton();
    }

    private Border UserBubble(UIElement? content = null)
    {
        var bubble = new Border { Style = Ui.Style("UserBubbleStyle"), HorizontalAlignment = HorizontalAlignment.Right, Child = content };
        bubble.SetBinding(MaxWidthProperty, new Microsoft.UI.Xaml.Data.Binding { Source = BubbleRuler, Path = new PropertyPath("MaxWidth") });
        return bubble;
    }

    /// <summary>用户消息带的附件：图片出缩略图，其余（含已删掉的图片）出文件名标签，悬停看完整路径。</summary>
    private StackPanel? AttachmentRow(IReadOnlyList<Attachment> files)
    {
        if (files.Count == 0)
        {
            return null;
        }
        var stack = new StackPanel { Spacing = 6, HorizontalAlignment = HorizontalAlignment.Right };
        var images = files.Where(f => f.Kind == AttachmentKind.Image && File.Exists(f.Path)).ToList();
        if (images.Count > 0 && Thumbnails(images.ConvertAll(f => f.Path), HorizontalAlignment.Right) is { } thumbs)
        {
            stack.Children.Add(thumbs);
        }
        foreach (var file in files.Except(images))
        {
            var chip = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            chip.Children.Add(Ui.Icon(file.Kind switch { AttachmentKind.Folder => "\uE8B7", AttachmentKind.Image => "\uE8B9", _ => "\uE8A5" }, size: 14));
            chip.Children.Add(new TextBlock { Text = file.Name, FontSize = 12.5, MaxWidth = 420, TextTrimming = TextTrimming.CharacterEllipsis });
            var border = new Border
            {
                Style = Ui.Style("AttachmentChipStyle"),
                Padding = new Thickness(10, 5, 10, 5),
                HorizontalAlignment = HorizontalAlignment.Right,
                Child = chip,
            };
            ToolTipService.SetToolTip(border, file.Path);
            stack.Children.Add(border);
        }
        return stack;
    }

    /// <summary>把当前会话的目录、概览与关联文件交给主窗口右栏；内容没变就不重画。</summary>
    private void ReportPane()
    {
        if (_session is not { } s || App.MainWindow is not { } window)
        {
            return;
        }
        var items = AllItems();
        // 工作中时长一直在走，每分钟重画一次
        var working = IsRunning && s.Status == SessionStatus.Working;
        var minutes = working ? DateTimeOffset.Now.ToUnixTimeSeconds() / 60 : 0;
        var key = $"{s.Status}|{IsRunning}|{s.Title}|{s.WorkspaceId}|{s.Account}|{items.Count}|{_parser?.TurnOutputTokens}|{_stats?.GetHashCode()}|{minutes}";
        if (key == _lastPaneKey)
        {
            return;
        }
        _lastPaneKey = key;
        var messages = items.Count(i => i.Kind is TranscriptItemKind.User or TranscriptItemKind.Reply);
        var workspace = s.WorkspaceId is { } wsId ? App.Services.Workspaces?.Get(wsId) : null;
        window.ShowSessionPane(new SessionPaneInfo(
            s, IsRunning, workspace, messages, _parser?.TurnOutputTokens ?? 0, _stats,
            SessionFilesExtractor.Extract(items, s.Cwd)));
    }

    // ---------------- 顶部 ----------------

    private void RenderHeader(Session s)
    {
        var name = string.IsNullOrWhiteSpace(s.Title) ? "新对话" : s.Title;
        var workspace = s.WorkspaceId is { } wsId ? App.Services.Workspaces?.Get(wsId)?.Name : null;
        TitleText.Text = workspace is null ? name : $"{workspace} · {name}";
        ShowRolePill();
        var toolName = s.Tool == SessionTool.Claude ? "Claude Code" : "agy";
        ToolTipService.SetToolTip(TitleText, $"{name}\n{toolName} · {s.Cwd}");
        ClaudeTile.Visibility = s.Tool == SessionTool.Claude ? Visibility.Visible : Visibility.Collapsed;
        AgyTile.Visibility = s.Tool == SessionTool.Claude ? Visibility.Collapsed : Visibility.Visible;
        var running = IsRunning;
        var opening = Hosting?.OpeningMessage(_sessionId) is not null;
        var (text, kind) = StatusText(s.Status, running);
        StatusDotHost.Visibility = running || opening ? Visibility.Visible : Visibility.Collapsed;
        WorkingDot.Visibility = kind == "working" || opening ? Visibility.Visible : Visibility.Collapsed;
        WaitingDot.Visibility = !opening && kind == "waiting" ? Visibility.Visible : Visibility.Collapsed;
        OnlineDot.Visibility = !opening && kind == "online" ? Visibility.Visible : Visibility.Collapsed;
        ErrorDot.Visibility = !opening && kind == "error" ? Visibility.Visible : Visibility.Collapsed;
        StatusLineText.Text = opening ? "正在启动" : running ? text : "";
        StatusLineText.Visibility = StatusLineText.Text.Length > 0 ? Visibility.Visible : Visibility.Collapsed;
        // 工作中 / 等确认的详情已经显示在输入框上方，这里不重复；不露「未运行 / 后台恢复」，输入直接自动续聊
        StatusLineDetail.Text = kind switch
        {
            "working" or "waiting" => "",
            "error" when Hosting?.LatestHook(_sessionId)?.Detail is { } detail => "· " + (detail.Length <= 60 ? detail : detail[..60] + "…"),
            _ when running || opening => _stats?.LastAt is { } last ? $"· 最近活动 {last.ToLocalTime():MM-dd HH:mm}" : "",
            _ => _stats?.LastAt is { } last ? $"最近活动 {last.ToLocalTime():MM-dd HH:mm}" : "",
        };
        ModelText.Text = _stats?.Model ?? "";
        var hasStatus = StatusDotHost.Visibility == Visibility.Visible
            || StatusLineText.Text.Length > 0
            || StatusLineDetail.Text.Length > 0
            || ModelText.Text.Length > 0;
        StatusPlate.Visibility = hasStatus ? Visibility.Visible : Visibility.Collapsed;

        var working = running && s.Status == SessionStatus.Working;
        var interruptSent = working && DateTimeOffset.Now < _interruptNoticeUntil;
        HeaderRing.IsActive = working;
        HeaderRing.Visibility = HeaderInterrupt.Visibility = working ? Visibility.Visible : Visibility.Collapsed;
        HeaderInterrupt.IsEnabled = WorkingInterrupt.IsEnabled = !interruptSent;
        WorkingInterruptText.Text = interruptSent ? "已发送打断…" : "Esc 打断";
        StopButton.IsEnabled = running;
        OutputButton.IsEnabled = running;
        UpdateSendButton();
        InputBox.PlaceholderText = running && s.Status == SessionStatus.Waiting && PendingQuestion() is not null
            ? "AI 正在等你回答上方询问：可直接点选提交，或在这里写下你的回答"
            : working
                ? $"发消息给 {toolName}（对方正忙，会排队，停下后送达）"
                : $"发消息给 {toolName}，可粘贴截图、拖入文件";
    }

    internal static (string Text, string Kind) StatusText(string status, bool running) => running ? status switch
    {
        SessionStatus.Working => ("工作中", "working"),
        SessionStatus.Waiting => ("等你确认", "waiting"),
        SessionStatus.Error => ("出错了", "error"),
        SessionStatus.Done => ("已回复", "online"),
        _ => ("在线 · 空闲", "online"),
    } : ("就绪", "ready");

    // ---------------- 「正在做什么」条 ----------------

    private void RenderActivity(Session s)
    {
        var running = IsRunning;
        var working = running && s.Status == SessionStatus.Working;
        RenderSteps(working);
        RenderWorkingNow(s, working && PendingQuestion() is null);
        if (!running || s.Status != SessionStatus.Waiting)
        {
            ActivityBar.Visibility = Visibility.Collapsed;
            return;
        }
        ActivityBar.Visibility = Visibility.Visible;
        var hook = Hosting?.LatestHook(_sessionId);
        ActivityText.Text = PendingQuestion() is not null
            ? "AI 在等你回答上方的询问"
            : $"AI 在等你确认：{hook?.WaitingDetail ?? hook?.Detail ?? "请在终端里处理"}";
    }

    private void RenderWorkingNow(Session s, bool show)
    {
        if (!show)
        {
            _workingTimer.Stop();
            _activity = null;
            WorkingRing.IsActive = false;
            WorkingNowBar.Visibility = Visibility.Collapsed;
            return;
        }
        // 只有工具正在执行时 hook 详情才算「正在做」；执行完就是在思考
        var hook = Hosting?.LatestHook(_sessionId);
        var activity = WorkingActivityExtractor.Extract(
            _parser?.Items ?? [], _parser?.TurnStartedAt, _parser?.TurnOutputTokens ?? 0,
            hook?.Event == "PreToolUse" ? hook.Detail : null, s.Cwd);
        if (activity != _activity)
        {
            _activity = activity;
            WorkingLabel.Text = WorkingActivityExtractor.OneLine(activity.ToolLabel);
            ToolTipService.SetToolTip(WorkingLabel, WorkingActivityExtractor.Tip(activity.ToolLabel));
            WorkingCommand.Text = WorkingActivityExtractor.OneLine(activity.Command);
            ToolTipService.SetToolTip(WorkingCommand, WorkingActivityExtractor.Tip(activity.Command));
            WorkingCommand.Visibility = activity.Command is null ? Visibility.Collapsed : Visibility.Visible;
            RenderElapsed();
        }
        WorkingNowBar.Visibility = Visibility.Visible;
        WorkingRing.IsActive = true;
        if (!_workingTimer.IsEnabled)
        {
            _workingTimer.Start();
        }
    }

    /// <summary>每秒只刷新两处用时文字。思考时没有「这一步」，只显示本轮用时，免得同一个数字出现两次。</summary>
    private void RenderElapsed()
    {
        if (_activity is not { } a)
        {
            return;
        }
        var now = DateTimeOffset.Now;
        WorkingStepTime.Text = a.StepStartedAt is { } step ? "· " + WorkingActivityExtractor.FormatElapsed(now - step) : "";
        var round = new List<string>();
        if (a.RoundStartedAt is { } started)
        {
            round.Add("本轮 " + WorkingActivityExtractor.FormatElapsed(now - started));
        }
        if (a.RoundOutputTokens > 0)
        {
            round.Add($"↓ {WorkingActivityExtractor.FormatTokens(a.RoundOutputTokens)} tokens");
        }
        WorkingRound.Text = string.Join(" · ", round);
    }

    // ---------------- 步骤清单条 ----------------

    private void RenderSteps(bool working)
    {
        var plan = _stats?.Steps;
        if (!SessionStepPlan.ShouldShow(plan, working))
        {
            StepsStrip.Visibility = Visibility.Collapsed;
            return;
        }
        StepsStrip.Visibility = Visibility.Visible;
        if (plan!.Equals(_shownSteps))
        {
            return;
        }
        _shownSteps = plan;
        StepsSummary.Text = plan.Summary;
        StepsCurrent.Text = plan.CurrentTitle ?? "";
        StepsList.Children.Clear();
        foreach (var step in plan.Steps)
        {
            StepsList.Children.Add(StepRows.Row(step));
        }
        RenderStepsExpanded();
    }

    private void OnStepsToggleClick(object sender, RoutedEventArgs e)
    {
        _stepsExpanded = !_stepsExpanded;
        RenderStepsExpanded();
    }

    private void RenderStepsExpanded()
    {
        StepsScroller.Visibility = _stepsExpanded ? Visibility.Visible : Visibility.Collapsed;
        StepsChevron.Glyph = _stepsExpanded ? "\uE70D" : "\uE70E";
        var hint = _stepsExpanded ? "收起步骤清单" : "展开步骤清单";
        ToolTipService.SetToolTip(StepsToggle, hint);
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(StepsToggle, $"{hint}：{StepsSummary.Text}");
    }

    // ---------------- 时间线 ----------------

    /// <summary>阅读列、输入区、提示条同宽居中，按可视区实时计算（留出内边距和滚动条）。</summary>
    private void OnScrollerSizeChanged(object sender, SizeChangedEventArgs e)
    {
        var available = e.NewSize.Width - Scroller.Padding.Left - Scroller.Padding.Right - 16;
        var width = ReadingWidth.For(available);
        ReadingColumn.Width = width;
        BubbleRuler.MaxWidth = ReadingWidth.Bubble(width);
        NoticeBar.MaxWidth = width;
        // 输入区自带左右各 24 的内边距
        InputPlate.Width = Math.Min(e.NewSize.Width, width + 48);
        // 窗口缩放、底部状态条显隐只改变可视高度，不算离底
        if (_pin.Pinned)
        {
            ScrollToBottomSoon();
        }
    }

    private void OnScrollerViewChanged(object? sender, ScrollViewerViewChangedEventArgs e)
    {
        _pin.OnScrolled(Scroller.VerticalOffset, Scroller.ScrollableHeight);
        UpdateNewMessageButton();
    }

    /// <summary>内容高度变了：新消息排版或窗口变宽就跟到底；用户自己展开折叠内容则不追底。</summary>
    private void OnReadingColumnSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (!_pin.Pinned)
        {
            return;
        }
        if (DateTimeOffset.Now < _followUntil || Math.Abs(e.NewSize.Width - e.PreviousSize.Width) > 0.5)
        {
            ScrollToBottomSoon();
        }
        else
        {
            _ui.TryEnqueue(DispatcherQueuePriority.Low, () => _pin.OnUserExpanded(Scroller.VerticalOffset, Scroller.ScrollableHeight));
        }
    }

    /// <summary>等这一轮布局完成后滚到底（排队期间用户往上翻了就不滚）。</summary>
    private void ScrollToBottomSoon() => _ui.TryEnqueue(DispatcherQueuePriority.Low, () =>
    {
        if (_pin.Pinned)
        {
            Scroller.UpdateLayout();
            Scroller.ChangeView(null, Scroller.ScrollableHeight, null, disableAnimation: true);
        }
    });

    private void FollowTail()
    {
        _followUntil = DateTimeOffset.Now.AddSeconds(1);
        ScrollToBottomSoon();
    }

    private void JumpToBottom()
    {
        _pin.JumpToBottom();
        UpdateNewMessageButton();
        FollowTail();
    }

    private void UpdateNewMessageButton() =>
        NewMessageButton.Visibility = _pin.HasUnread ? Visibility.Visible : Visibility.Collapsed;

    private void OnNewMessageClick(object sender, RoutedEventArgs e)
    {
        JumpToBottom();
        InputBox.Focus(FocusState.Programmatic);
    }

    private void ReadTranscript(Session s)
    {
        var path = TranscriptLocator.Resolve(s, App.Services.UserProfile);
        if (path is null)
        {
            if (_pager is not null)
            {
                _pager = null;
                _parser = null;
                _stats = null;
                ClearTimeline();
            }
            return;
        }
        var fresh = false;
        if (_pager is null || !string.Equals(_pager.Path, path, StringComparison.OrdinalIgnoreCase))
        {
            _pager = new TranscriptPager(path);
            _parser = new TranscriptParser(s.Tool);
            _stats = null;
            ClearTimeline();
            fresh = true;
        }

        IReadOnlyList<string> lines;
        try
        {
            // 首次只读尾部 512KB，之后只读追加的整行
            lines = _pager.ReadNew();
        }
        catch (IOException)
        {
            return;
        }
        if (_pager.WasReset)
        {
            _parser!.Reset();
            ClearTimeline();
            fresh = true;
        }
        if (lines.Count > 0)
        {
            _parser!.Feed(lines);
        }
        if (lines.Count > 0 || fresh)
        {
            _ = RefreshStatsAsync(path, s.Tool);
        }
        // 空闲轮询：没有新行、运行/工作状态也没变（询问卡片能否作答、最后工具胶囊要不要转圈）就什么都不做
        var interactive = IsRunning;
        var working = interactive && s.Status == SessionStatus.Working;
        if (lines.Count == 0 && !fresh && interactive == _lastInteractive && working == _lastWorking)
        {
            return;
        }
        _lastInteractive = interactive;
        _lastWorking = working;
        if (lines.Count > 0 || fresh)
        {
            var previous = LastMessageBlock(_blocks);
            _blocks = TimelineBlocks.Build(AllItems());
            _newMessage = LastMessageBlock(_blocks) is { } last && !last.SameAs(previous);
        }
        if (fresh)
        {
            // 末尾有超大输出时 512KB 里可能只有一两块：自动往前补几页，免得打开就是空荡荡一屏
            for (var i = 0; i < FirstScreenExtraPages && _blocks.Count < FirstScreenBlocks && LoadEarlierFromFile(); i++)
            {
            }
            _windowStart = -1;
            _lastInteractive = interactive;
            _lastWorking = working;
        }
        SyncTimeline(lines.Count > 0);
    }

    /// <summary>在后台线程重读概览（只读新增部分）；读的过程中又有新内容就再读一次。</summary>
    private async Task RefreshStatsAsync(string path, SessionTool tool)
    {
        _statsDirty = true;
        if (_statsReading)
        {
            return;
        }
        _statsReading = true;
        try
        {
            while (_statsDirty && !_left)
            {
                _statsDirty = false;
                var stats = await Task.Run(() => App.Services.SessionStats.Read(path, tool));
                if (_left || stats is null)
                {
                    return;
                }
                // 读的过程中换了会话文件（/clear）：改读新文件
                if (_pager?.Path is { } current && !string.Equals(current, path, StringComparison.OrdinalIgnoreCase))
                {
                    path = current;
                    _statsDirty = true;
                    continue;
                }
                _stats = stats;
            }
        }
        finally
        {
            _statsReading = false;
        }
        Tick();
    }

    private const int FirstScreenBlocks = 12;
    private const int FirstScreenExtraPages = 6;

    // 本次读到的内容里有没有新消息（工具步骤不算）
    private bool _newMessage;

    private static TimelineBlock? LastMessageBlock(IReadOnlyList<TimelineBlock> blocks) =>
        blocks.LastOrDefault(b => b.Kind != TimelineBlockKind.Tools);

    /// <summary>更早翻出来的条目 + 实时解析的尾部。</summary>
    private IReadOnlyList<TranscriptItem> AllItems()
    {
        if (_parser is null)
        {
            return _olderItems;
        }
        if (_olderItems.Count == 0)
        {
            return _parser.Items;
        }
        var all = new List<TranscriptItem>(_olderItems.Count + _parser.Items.Count);
        all.AddRange(_olderItems);
        all.AddRange(_parser.Items);
        return all;
    }

    private void ClearTimeline()
    {
        _olderItems.Clear();
        _olderResults.Clear();
        _views.Clear();
        TimelineStack.Children.Clear();
        _blocks = [];
        _windowStart = -1;
        _lastInteractive = null;
        _lastWorking = null;
        _shownSteps = null;
        _lastPaneKey = null;
        StepsStrip.Visibility = Visibility.Collapsed;
        _pin.JumpToBottom();
        UpdateNewMessageButton();
        LoadEarlierButton.Visibility = Visibility.Collapsed;
    }

    /// <summary>按块比对：没变的保留，变了的替换，新增的追加；询问卡片在「能否作答」变化时也重建。</summary>
    private void SyncTimeline(bool hasNewLines)
    {
        if (_parser is null)
        {
            return;
        }
        var blocks = _blocks;
        var pending = PendingQuestion(blocks);
        var interactive = IsRunning;
        var working = interactive && _session?.Status == SessionStatus.Working;
        var changed = false;

        // 尾部窗口：首次只渲染最近一页，起点锚定后新块只在尾部追加
        var start = _windowStart < 0 ? TimelineWindow.InitialStart(blocks.Count) : TimelineWindow.Keep(_windowStart, blocks.Count);
        if (_windowStart >= 0 && start != _windowStart)
        {
            _views.Clear();
            TimelineStack.Children.Clear();
        }
        _windowStart = start;
        var visibleCount = blocks.Count - start;

        for (var i = 0; i < visibleCount; i++)
        {
            var block = blocks[start + i];
            var wantInteractive = block.Kind switch
            {
                TimelineBlockKind.Question => ReferenceEquals(block.First, pending) && interactive,
                // 工具胶囊只有在「实时工作中 + 它是最后一块 + 还有 Pending 步骤」时才转圈；状态一变立刻重建停转
                TimelineBlockKind.Tools => working && start + i == blocks.Count - 1 && block.Items.Any(t => t.ToolStatus == ToolCallStatus.Pending),
                _ => false,
            };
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
        while (_views.Count > visibleCount)
        {
            _views.RemoveAt(_views.Count - 1);
            TimelineStack.Children.RemoveAt(TimelineStack.Children.Count - 1);
            changed = true;
        }

        UpdateFooters();
        UpdateLoadEarlier();
        EmptyText.Visibility = _views.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        if (changed || hasNewLines)
        {
            ReportPane();
        }
        if (changed || hasNewLines)
        {
            if (_pin.OnTailChanged(isMessage: hasNewLines && _newMessage))
            {
                FollowTail();
            }
            UpdateNewMessageButton();
        }
    }

    /// <summary>每轮最后一条回复的时间 / 复制常显，其余悬停或键盘聚焦才显示。</summary>
    private void UpdateFooters()
    {
        var blocks = _views.ConvertAll(v => v.Block);
        for (var i = 0; i < _views.Count; i++)
        {
            if (_views[i].Footer is { } footer)
            {
                var pinned = TimelineBlocks.IsRoundLastReply(blocks, i);
                if (footer.Tag is not bool old || old != pinned)
                {
                    footer.Tag = pinned;
                    footer.Opacity = pinned ? 1 : 0;
                }
            }
        }
    }

    private void UpdateLoadEarlier()
    {
        var fileHasMore = _pager?.HasEarlier == true;
        LoadEarlierButton.Visibility = _windowStart > 0 || fileHasMore ? Visibility.Visible : Visibility.Collapsed;
        LoadEarlierButton.Content = _windowStart > 0
            ? string.Format(CultureInfo.CurrentCulture, "加载更早记录（剩余 {0} 条{1}）", _windowStart, fileHasMore ? "以上" : "")
            : "加载更早记录";
    }

    /// <summary>
    /// 向上多展开一页，保持当前阅读位置不跳：先用已解析但没渲染的块；用完了再从文件往前读 512KB
    /// （读到的一页没有可显示的内容就继续往前翻）。
    /// </summary>
    private void OnLoadEarlierClick(object sender, RoutedEventArgs e)
    {
        if (_windowStart <= 0 && !LoadEarlierFromFile())
        {
            UpdateLoadEarlier();
            return;
        }
        if (_windowStart <= 0)
        {
            return;
        }
        var newStart = TimelineWindow.LoadEarlier(_windowStart);
        var pending = PendingQuestion(_blocks);
        var interactive = IsRunning;
        var extentBefore = Scroller.ExtentHeight;
        var offsetBefore = Scroller.VerticalOffset;
        for (var i = _windowStart - 1; i >= newStart; i--)
        {
            var block = _blocks[i];
            var view = BuildBlock(block, block.Kind == TimelineBlockKind.Question && ReferenceEquals(block.First, pending) && interactive);
            _views.Insert(0, view);
            TimelineStack.Children.Insert(0, view.Element);
        }
        _windowStart = newStart;
        UpdateFooters();
        UpdateLoadEarlier();
        Scroller.UpdateLayout();
        Scroller.ChangeView(null, offsetBefore + (Scroller.ExtentHeight - extentBefore), null, disableAnimation: true);
    }

    /// <summary>从文件往前读，直到多出可显示的块或到文件开头；返回是否多出了块（多出的块排在窗口起点之前）。</summary>
    private bool LoadEarlierFromFile()
    {
        if (_pager is null || _parser is null || _session is null)
        {
            return false;
        }
        while (_pager.HasEarlier)
        {
            TranscriptPage page;
            try
            {
                page = _pager.ReadEarlier();
            }
            catch (IOException)
            {
                return false;
            }
            // 先喂更早的一页，再喂紧随其后的已读行，让更早那页里工具调用的结果状态回填；只取更早那页产生的条目
            var parser = new TranscriptParser(_session.Tool);
            parser.Feed(page.Lines);
            var count = parser.Items.Count;
            parser.ResolveFrom(_parser.OrphanResults);
            parser.ResolveFrom(_olderResults);
            foreach (var (id, result) in parser.OrphanResults)
            {
                _olderResults[id] = result;
            }
            parser.Feed(page.Following);
            if (count == 0)
            {
                continue;
            }
            var oldCount = _blocks.Count;
            _olderItems.InsertRange(0, parser.Items.Take(count));
            _blocks = TimelineBlocks.Build(AllItems());
            var added = _blocks.Count - oldCount;
            if (added <= 0)
            {
                continue;
            }
            // 已渲染的块整体后移 added 个位置；交界处若合并成新块，让下次轮询按块替换
            _windowStart += added;
            _lastInteractive = null;
            return true;
        }
        return false;
    }

    private TranscriptItem? PendingQuestion() => PendingQuestion(_blocks);

    /// <summary>最新一条还没回答的询问（只认最后一张询问卡片）。</summary>
    private static TranscriptItem? PendingQuestion(IReadOnlyList<TimelineBlock> blocks) =>
        blocks.LastOrDefault(b => b.Kind == TimelineBlockKind.Question)?.First is { Question.IsResolved: false } q ? q : null;

    private BlockView BuildBlock(TimelineBlock block, bool interactive)
    {
        switch (block.Kind)
        {
            case TimelineBlockKind.User:
                return FoldableMessage(block, block.First, user: true);
            case TimelineBlockKind.Reply:
                return FoldableMessage(block, block.First, user: false);
            case TimelineBlockKind.Question:
            {
                var item = block.First;
                var card = new QuestionCard(
                    item.Question!,
                    interactive ? answer => SubmitAnswerAsync(answer, item.ToolCallId) : null,
                    () => OnOpenTerminalClick(this, new RoutedEventArgs()),
                    item.Question!.IsResolved ? null : "会话没在运行：直接在下面发消息说明你的选择即可");
                return new BlockView(block, Plate(card), null, interactive);
            }
            default:
                return new BlockView(block, ToolCapsule(block, interactive), null, interactive);
        }
    }

    /// <summary>
    /// 消息正文：超过 1400 字或 24 行默认折叠成预览，下方「展开全部 / 收起」（状态按块记，轮询不重置）；
    /// 提到的本机 .md 文档出快捷芯片，点开在海印里阅读。
    /// </summary>
    private BlockView FoldableMessage(TimelineBlock block, TranscriptItem item, bool user)
    {
        // 用户消息末尾的附件清单换成缩略图与文件标签，不露原始路径
        var (body, files) = user ? Attachments.SplitMessage(item.Text) : (item.Text, []);
        var fold = MarkdownFold.Message(body);
        var key = $"{block.Kind}|{item.Timestamp:O}|{item.Text.Length}|{item.Text.GetHashCode(StringComparison.Ordinal)}";
        var container = user
            ? UserBubble()
            : new Border { Style = Ui.Style(_wallpaperOn ? "ReplyCardWallpaperStyle" : "ReplyCardStyle") };
        // 回复里提到的文档芯片放在卡片内、正文下方
        var inner = new StackPanel { Spacing = 10 };
        container.Child = inner;
        if (body.Length == 0)
        {
            container.Visibility = Visibility.Collapsed;
        }
        var extras = new List<FrameworkElement>();
        if (AttachmentRow(files) is { } attached)
        {
            extras.Add(attached);
        }
        HyperlinkButton? toggle = null;
        void Render()
        {
            var expanded = !fold.Folded || _expandedMessages.Contains(key);
            var text = MarkdownView.Render(expanded ? body : fold.Preview, onAccent: user, baseDirectory: _session?.Cwd);
            if (inner.Children.Count == 0)
            {
                inner.Children.Add(text);
            }
            else
            {
                inner.Children[0] = text;
            }
            if (toggle is not null)
            {
                toggle.Content = expanded
                    ? "收起"
                    : string.Format(CultureInfo.CurrentCulture, "展开全部（共 {0} 字 / {1} 行）", fold.Chars, fold.Lines);
            }
        }
        if (fold.Folded)
        {
            toggle = new HyperlinkButton
            {
                Padding = new Thickness(4, 2, 4, 2),
                FontSize = 12.5,
                HorizontalAlignment = user ? HorizontalAlignment.Right : HorizontalAlignment.Left,
            };
            toggle.Click += (_, _) =>
            {
                if (!_expandedMessages.Remove(key))
                {
                    _expandedMessages.Add(key);
                }
                Render();
            };
            extras.Add(toggle);
        }
        Render();

        var docs = Attachments.ExtractMarkdownPaths(body, _session?.Cwd);
        if (docs.Count > 0)
        {
            var chips = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, HorizontalAlignment = user ? HorizontalAlignment.Right : HorizontalAlignment.Left };
            foreach (var doc in docs.Take(6))
            {
                var chip = Ui.SubtleButton("\uE8A5", Path.GetFileName(doc), "在海印里阅读 " + doc, async (_, _) => await MarkdownPreview.ShowAsync(XamlRoot, ActualTheme, doc));
                chip.Style = Ui.Style("AttachmentChipButtonStyle");
                Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(chip, "阅读 " + Path.GetFileName(doc));
                chips.Children.Add(chip);
            }
            if (user)
            {
                extras.Add(chips);
            }
            else
            {
                inner.Children.Add(chips);
            }
        }
        return Message(block, container, item, user ? HorizontalAlignment.Right : HorizontalAlignment.Left, extras);
    }

    /// <summary>消息块：正文 + 折叠开关 / 文档芯片 + 图片缩略图 + 悬停显示的时间与复制。</summary>
    private BlockView Message(TimelineBlock block, FrameworkElement body, TranscriptItem item, HorizontalAlignment align, IReadOnlyList<FrameworkElement> extras)
    {
        var stack = new StackPanel { Spacing = 4, HorizontalAlignment = align == HorizontalAlignment.Right ? HorizontalAlignment.Right : HorizontalAlignment.Stretch };
        stack.Children.Add(body);
        foreach (var extra in extras)
        {
            stack.Children.Add(extra);
        }
        var mentioned = Attachments.ExtractImagePaths(align == HorizontalAlignment.Right ? Attachments.SplitMessage(item.Text).Body : item.Text);
        if (Thumbnails(mentioned, align) is { } thumbs)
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
        footer.Children.Add(Ui.CopyButton("复制", "复制这条消息", () => item.Text));
        // 有背景图时时间与复制垫底板；悬停显隐作用在底板上
        var footerHost = Plate(footer, new Thickness(2, 0, 2, 0));
        if (!ReferenceEquals(footerHost, footer))
        {
            footerHost.HorizontalAlignment = align;
            footerHost.Opacity = 0;
            footer.Opacity = 1;
        }
        footerHost.Margin = new Thickness(0, 0, 0, -8);
        stack.Children.Add(footerHost);

        var host = new Grid { Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent) };
        host.Children.Add(stack);
        if (align == HorizontalAlignment.Right)
        {
            // 用户消息开启新的一段，和上一轮拉开
            host.Margin = new Thickness(0, 10, 0, 0);
        }
        host.PointerEntered += (_, _) => footerHost.Opacity = 1;
        host.PointerExited += (_, _) => footerHost.Opacity = footerHost.Tag is true ? 1 : 0;
        footer.GotFocus += (_, _) => footerHost.Opacity = 1;
        footer.LostFocus += (_, _) => footerHost.Opacity = footerHost.Tag is true ? 1 : 0;
        return new BlockView(block, host, footerHost, false);
    }

    /// <summary>连续工具调用折叠成一行，点开可看每一步的命令 / 文件路径。</summary>
    private StackPanel ToolCapsule(TimelineBlock block, bool showSpinner)
    {
        var key = block.First.ToolCallId ?? $"{block.First.ToolName}-{block.First.Timestamp:O}";
        // 中途失败又继续做下去的不标红（摘要里仍写「失败 N」），最后一步失败才标
        var endedFailed = block.Items[^1].ToolStatus == ToolCallStatus.Failed;

        var failed = block.Items.Count(t => t.ToolStatus == ToolCallStatus.Failed);
        var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        header.Children.Add(showSpinner ? StatusGlyph(ToolCallStatus.Pending)
            : endedFailed ? Ui.Icon("\uE7BA", "ErrorIconStyle", 13) : Ui.Icon("\uE90F", "KindOtherIconStyle", 13));
        header.Children.Add(new TextBlock { Text = TimelineBlocks.Summary(block.Items, withFailed: false), FontSize = 12.5, VerticalAlignment = VerticalAlignment.Center });
        if (failed > 0)
        {
            header.Children.Add(new TextBlock { Text = $"· 失败 {failed}", Style = Ui.Style("ErrorTextStyle"), FontSize = 12.5, VerticalAlignment = VerticalAlignment.Center });
        }

        var list = new StackPanel();
        foreach (var step in ToolRow.Build(block.Items))
        {
            if (list.Children.Count > 0)
            {
                list.Children.Add(new Microsoft.UI.Xaml.Shapes.Rectangle { Height = 1, Margin = new Thickness(38, 0, 0, 0), Style = Ui.Style("PaneDividerStyle") });
            }
            list.Children.Add(StepRow(step, allowPendingSpinner: showSpinner));
        }

        var chevron = new FontIcon { FontSize = 10, VerticalAlignment = VerticalAlignment.Center };
        header.Children.Add(chevron);
        var details = new Border { Style = Ui.Style("ToolCapsuleStyle"), Padding = new Thickness(0, 4, 0, 4), Child = list };
        var toggle = new Button
        {
            Content = header,
            Style = Ui.Style("ToolPillButtonStyle"),
            HorizontalAlignment = HorizontalAlignment.Left,
        };
        void Update()
        {
            var expanded = _expandedTools.Contains(key);
            details.Visibility = expanded ? Visibility.Visible : Visibility.Collapsed;
            chevron.Glyph = expanded ? "\uE70D" : "\uE76C";
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(toggle, $"{(expanded ? "收起" : "展开")}{block.Items.Count} 个步骤");
        }
        toggle.Click += (_, _) =>
        {
            if (!_expandedTools.Remove(key))
            {
                _expandedTools.Add(key);
            }
            Update();
        };
        Update();
        var panel = new StackPanel { Spacing = 6 };
        panel.Children.Add(toggle);
        panel.Children.Add(details);
        return panel;
    }

    /// <summary>步骤一行：彩色图标、动词、命令或文件名（单行，悬停看全文）、右侧结果。</summary>
    private static Grid StepRow(ToolRow step, bool allowPendingSpinner)
    {
        var (glyph, style) = step.Kind switch
        {
            ToolKind.Read => ("\uE8A5", "KindReadIconStyle"),
            ToolKind.Command => ("\uE756", "KindCommandIconStyle"),
            ToolKind.Write or ToolKind.Edit => ("\uE70F", "KindEditIconStyle"),
            ToolKind.Search => ("\uE721", "KindSearchIconStyle"),
            _ => ("\uE90F", "KindOtherIconStyle"),
        };
        var row = new Grid
        {
            ColumnSpacing = 8,
            Padding = new Thickness(14, 7, 14, 7),
            Background = new Microsoft.UI.Xaml.Media.SolidColorBrush(Microsoft.UI.Colors.Transparent),
        };
        foreach (var width in new[] { new GridLength(16), GridLength.Auto, GridLength.Auto, new GridLength(1, GridUnitType.Star), GridLength.Auto })
        {
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = width });
        }
        void Add(FrameworkElement element, int column)
        {
            element.VerticalAlignment = VerticalAlignment.Center;
            Grid.SetColumn(element, column);
            row.Children.Add(element);
        }
        Add(Ui.Icon(glyph, style, 14), 0);
        if (step.Verb.Length > 0)
        {
            Add(new TextBlock { Text = step.Verb, FontSize = 12.5, Style = Ui.Style("SecondaryTextStyle") }, 1);
        }
        var text = new TextBlock { Text = step.Text, FontSize = 12.5, TextTrimming = TextTrimming.CharacterEllipsis, TextWrapping = TextWrapping.NoWrap };
        if (step.Kind == ToolKind.Command)
        {
            text.FontFamily = Ui.Mono;
            text.FontSize = 12;
        }
        if (step.Folder is { } folder)
        {
            text.MaxWidth = 360;
            Add(text, 2);
            Add(new TextBlock { Text = folder, Style = Ui.Style("TertiaryCaptionStyle"), TextTrimming = TextTrimming.CharacterEllipsis, TextWrapping = TextWrapping.NoWrap }, 3);
        }
        else
        {
            Add(text, 2);
            Grid.SetColumnSpan(text, 2);
        }
        Add(step.Status switch
        {
            ToolCallStatus.Failed => Ui.Icon("\uE711", "ErrorIconStyle", 12),
            ToolCallStatus.Pending when allowPendingSpinner => StatusGlyph(ToolCallStatus.Pending),
            _ => Ui.Icon("\uE73E", "DoneIconStyle", 12),
        }, 4);
        ToolTipService.SetToolTip(row, new ToolTip { Content = new TextBlock { Text = step.Tip, TextWrapping = TextWrapping.Wrap, MaxLines = 30 } });
        return row;
    }

    private static FrameworkElement StatusGlyph(ToolCallStatus status) => status switch
    {
        ToolCallStatus.Pending => new ProgressRing { IsActive = true, Width = 12, Height = 12, VerticalAlignment = VerticalAlignment.Center },
        ToolCallStatus.Failed => Ui.Icon("\uE711", "CriticalIconStyle", 12),
        _ => Ui.Icon("\uE73E", "MutedIconStyle", 12),
    };

    // ---------------- 图片缩略图与大图预览 ----------------

    private StackPanel? Thumbnails(IReadOnlyList<string> candidates, HorizontalAlignment align)
    {
        var paths = candidates.Where(File.Exists).Take(6).ToList();
        if (paths.Count == 0)
        {
            return null;
        }
        var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, HorizontalAlignment = align };
        foreach (var path in paths)
        {
            var image = new Image { Height = 96, Stretch = Microsoft.UI.Xaml.Media.Stretch.Uniform };
            _ = LoadImageAsync(image, path, 192);
            var frame = new Border { Child = image, CornerRadius = new CornerRadius(8) };
            var button = new Button { Content = frame, Padding = new Thickness(2), Style = Ui.Style("SubtleButtonStyle") };
            ToolTipService.SetToolTip(button, path);
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, "预览图片 " + Path.GetFileName(path));
            button.Click += async (_, _) => await PreviewImageAsync(path);
            row.Children.Add(button);
        }
        return row;
    }

    private static Task LoadImageAsync(Image target, string path, int decodeHeight) =>
        ImagePreview.LoadAsync(target, path, decodeHeight);

    private Task PreviewImageAsync(string path) => ImagePreview.ShowAsync(XamlRoot, ActualTheme, path);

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
        SaveDraft();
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
                SaveDraft();
            });
            chip.Children.Add(remove);
            var border = new Border { Style = Ui.Style("AttachmentChipStyle"), Child = chip };
            ToolTipService.SetToolTip(border, attachment.Path);
            AttachmentsPanel.Children.Add(border);
        }
        AttachmentsScroller.Visibility = _attachments.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        UpdateSendButton();
    }

    // ---------------- 发送与作答 ----------------

    /// <summary>Esc 直接打断正在工作的 AI（避让弹窗、菜单与输入法，规则见 <see cref="EscapeInterruptPolicy"/>）。</summary>
    private void OnRootPreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != Windows.System.VirtualKey.Escape || e.Handled)
        {
            return;
        }
        var context = new EscapeKeyContext
        {
            Running = IsRunning,
            Status = App.Services.Sessions?.Get(_sessionId)?.Status,
            HasModifiers = IsDown(Windows.System.VirtualKey.Control) || IsDown(Windows.System.VirtualKey.Menu) || IsDown(Windows.System.VirtualKey.Shift)
                || IsDown(Windows.System.VirtualKey.LeftWindows) || IsDown(Windows.System.VirtualKey.RightWindows),
            IsRepeat = e.KeyStatus.WasKeyDown,
            HasOverlay = Ui.IsDialogOpen || HasOpenPopup(),
            // 取消候选的那一下 Esc 可能在组字结束事件之后才到，留一点余量
            IsComposing = _composing || DateTimeOffset.Now - _composingEndedAt < TimeSpan.FromMilliseconds(150),
        };
        if (EscapeInterruptPolicy.ShouldInterrupt(context, DateTimeOffset.Now, _lastInterrupt))
        {
            e.Handled = true;
            _ = InterruptAsync();
        }
    }

    private static bool IsDown(Windows.System.VirtualKey key) =>
        InputKeyboardSource.GetKeyStateForCurrentThread(key).HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);

    /// <summary>菜单、下拉等弹层开着（悬停提示不算）。</summary>
    private bool HasOpenPopup() =>
        Microsoft.UI.Xaml.Media.VisualTreeHelper.GetOpenPopupsForXamlRoot(XamlRoot).Any(p => p.Child is not ToolTip);

    /// <summary>发出打断，按钮短暂显示「已发送打断…」（状态离开「工作中」就提前复位）。</summary>
    private async Task InterruptAsync()
    {
        if (Hosting?.SendEscape(_sessionId) != true)
        {
            return;
        }
        _lastInterrupt = DateTimeOffset.Now;
        _interruptNoticeUntil = _lastInterrupt.Value.AddMilliseconds(1200);
        Tick();
        await Task.Delay(1250);
        if (_session is not null)
        {
            RenderHeader(_session);
        }
    }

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

    private DateTimeOffset _lastSendAt;

    /// <summary>圆键此刻是不是「打断」：AI 在工作且没有要发的内容；刚发完的一小会儿不算，免得双击发送误打断。</summary>
    private bool IsStopMode =>
        IsRunning && _session?.Status == SessionStatus.Working && !_sending
        && string.IsNullOrWhiteSpace(InputBox.Text) && _attachments.Count == 0
        && DateTimeOffset.Now - _lastSendAt > TimeSpan.FromSeconds(1);

    private void OnSendClick(object sender, RoutedEventArgs e) => _ = IsStopMode ? InterruptAsync() : SendAsync();

    /// <summary>圆键在「发送」与「打断」之间切换；没内容可发时置灰。</summary>
    private void UpdateSendButton()
    {
        var stop = IsStopMode;
        var hasContent = !string.IsNullOrWhiteSpace(InputBox.Text) || _attachments.Count > 0;
        SendIcon.Glyph = stop ? "\uE71A" : "\uE74A";
        SendButton.IsEnabled = Hosting is not null && _session is not null && !_sending
            && (stop ? DateTimeOffset.Now >= _interruptNoticeUntil : hasContent);
        var name = stop ? "打断" : "发送";
        if (Microsoft.UI.Xaml.Automation.AutomationProperties.GetName(SendButton) != name || ToolTipService.GetToolTip(SendButton) is null)
        {
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(SendButton, name);
            ToolTipService.SetToolTip(SendButton, stop ? "打断（Esc）" : "发送（Enter），Shift + Enter 换行");
        }
    }

    private void OnInputFocusChanged(object sender, RoutedEventArgs e) =>
        ComposerCard.Style = Ui.Style(InputBox.FocusState == FocusState.Unfocused ? "ComposerCardStyle" : "ComposerCardFocusedStyle");

    private async void OnAttachClick(object sender, RoutedEventArgs e)
    {
        try
        {
            foreach (var path in await Pickers.PickFilesAsync())
            {
                AddAttachment(path);
            }
        }
        catch (InvalidOperationException ex)
        {
            ShowNotice(InfoBarSeverity.Error, "没能添加文件", ex.Message);
        }
    }

    /// <summary>发送：正文 + 附件路径；AI 正在等询问回答时走「先取消终端弹窗再投递」。</summary>
    private async Task SendAsync()
    {
        var message = Attachments.BuildMessage(InputBox.Text, _attachments);
        if (message.Length == 0 || Hosting is null || _sending)
        {
            return;
        }
        _sending = true;
        _lastSendAt = DateTimeOffset.Now;
        UpdateSendButton();
        try
        {
            if (IsRunning && _session?.Status == SessionStatus.Waiting && PendingQuestion() is { } pending)
            {
                await Hosting.AnswerQuestionAsync(_sessionId, message, pending.ToolCallId);
            }
            else
            {
                // 离线会话恢复 agy 可能等切号锁 / 租约，放后台避免卡界面线程
                var hosting = Hosting;
                var id = _sessionId;
                await Task.Run(() => hosting.Send(id, message));
            }
            InputBox.Text = "";
            _attachments.Clear();
            RenderAttachments();
            DraftStore.Clear(_sessionId);
            NoticeBar.IsOpen = false;
            JumpToBottom();
            InputBox.Focus(FocusState.Programmatic);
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

    private void OnInterruptClick(object sender, RoutedEventArgs e) => _ = InterruptAsync();

    private string? _rolePillKey;

    /// <summary>标题旁的角色标签；角色删了就不显示。</summary>
    private void ShowRolePill()
    {
        var role = App.Services.Roles?.Get(_session?.RoleId);
        var key = role is null ? null : role.Name + role.Color;
        if (key != _rolePillKey)
        {
            _rolePillKey = key;
            RolePillHost.Content = role is null ? null : Ui.RolePill(role.Name, role.Color);
        }
    }

    /// <summary>打开「⋯」时列出可选账号（Claude 或 agy；多于一个账号或会话绑了指定账号时才显示）。</summary>
    private void OnMoreMenuOpening(object? sender, object e)
    {
        if (_session is not { } session)
        {
            AccountMenu.Visibility = Visibility.Collapsed;
            return;
        }
        var accounts = session.Tool == SessionTool.Claude
            ? new string?[] { null }.Concat(App.Services.ClaudeAccounts.List()).ToList()
            : App.Services.AgyAccounts.List().Select(p => (string?)p.Name).ToList();
        var show = accounts.Count > 1 || session.Account is not null;
        AccountMenu.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        AccountMenu.Items.Clear();
        foreach (var account in accounts)
        {
            var item = new RadioMenuFlyoutItem { Text = App.Services.AccountLabel(session.Tool, account), IsChecked = _session?.Account == account, GroupName = "account" };
            item.Click += async (_, _) =>
            {
                if (_session?.Account != account && await ConfirmStopIfBusyAsync())
                {
                    Hosting?.ChangeAccount(_sessionId, account);
                    Tick();
                }
            };
            AccountMenu.Items.Add(item);
        }
    }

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
    private Task<bool> ConfirmStopIfBusyAsync() => SessionActions.ConfirmStopIfBusyAsync(XamlRoot, ActualTheme, _session);

    /// <summary>在 Windows Terminal 里接上后台这个会话，直接看和操作；不结束会话。</summary>
    private async void OnOpenTerminalClick(object sender, RoutedEventArgs e)
    {
        if (_session is not { } session)
        {
            return;
        }
        if (await SessionActions.OpenInTerminalAsync(session) is { } error)
        {
            ShowNotice(InfoBarSeverity.Error, error.Title, error.Message);
        }
        else
        {
            ShowNotice(InfoBarSeverity.Informational, "已在终端打开", "终端里看到的就是后台这个会话，可以直接操作；看完关掉终端或按 Ctrl+] 断开，会话照常运行。");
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
