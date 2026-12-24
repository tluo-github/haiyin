using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Transcripts;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Navigation;

namespace Haiyin.App.Views;

/// <summary>时间线上的一条（x:Bind 用，不可变；状态变了整条替换）。</summary>
public sealed class ChatItem
{
    internal ChatItem(TranscriptItem item)
    {
        Source = item;
        Text = item.Text;
        UserVisibility = item.Kind == TranscriptItemKind.User ? Visibility.Visible : Visibility.Collapsed;
        ReplyVisibility = item.Kind == TranscriptItemKind.Reply ? Visibility.Visible : Visibility.Collapsed;
        ToolVisibility = item.Kind == TranscriptItemKind.Tool ? Visibility.Visible : Visibility.Collapsed;
        IsPending = item.ToolStatus == ToolCallStatus.Pending;
        PendingVisibility = IsPending ? Visibility.Visible : Visibility.Collapsed;
        OkVisibility = item.ToolStatus == ToolCallStatus.Ok ? Visibility.Visible : Visibility.Collapsed;
        FailedVisibility = item.ToolStatus == ToolCallStatus.Failed ? Visibility.Visible : Visibility.Collapsed;
    }

    internal TranscriptItem Source { get; }
    public string Text { get; }
    public Visibility UserVisibility { get; }
    public Visibility ReplyVisibility { get; }
    public Visibility ToolVisibility { get; }
    public bool IsPending { get; }
    public Visibility PendingVisibility { get; }
    public Visibility OkVisibility { get; }
    public Visibility FailedVisibility { get; }
}

/// <summary>
/// 单会话对话页：内容只读会话 JSONL（增量），状态只看 hooks 写回的会话表；
/// 消息经托管的伪终端投递，会话没在跑时发消息会自动恢复。
/// </summary>
public sealed partial class ChatPage : Page
{
    private readonly ObservableCollection<ChatItem> _items = [];
    private readonly DispatcherQueue _ui = DispatcherQueue.GetForCurrentThread();
    private readonly DispatcherTimer _timer = new() { Interval = TimeSpan.FromMilliseconds(600) };
    private string _sessionId = "";
    private Session? _session;
    private TranscriptParser? _parser;
    private TranscriptTail? _tail;

    public ChatPage()
    {
        InitializeComponent();
        Timeline.ItemsSource = _items;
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
    }

    private void RenderHeader(Session s)
    {
        TitleText.Text = string.IsNullOrWhiteSpace(s.Title) ? "新对话" : s.Title;
        var running = Hosting?.IsRunning(s.Id) == true;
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
        SendButton.IsEnabled = Hosting is not null;
        if (s.Status == SessionStatus.Waiting && running && !NoticeBar.IsOpen)
        {
            ShowNotice(InfoBarSeverity.Warning, "AI 在等你确认或回答",
                "回答卡片会在下一步（W04）支持；现在可以直接在下面输入回复，或点「在终端打开」处理。");
        }
    }

    internal static (string Text, string Kind) StatusText(string status, bool running) => running ? status switch
    {
        SessionStatus.Working => ("工作中", "working"),
        SessionStatus.Waiting => ("等你确认", "waiting"),
        SessionStatus.Error => ("出错了", "error"),
        SessionStatus.Done => ("已回复", "online"),
        _ => ("在线 · 空闲", "online"),
    } : ("未运行 · 发消息会自动恢复", "offline");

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
            _items.Clear();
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
            _items.Clear();
        }
        if (lines.Count == 0)
        {
            EmptyText.Visibility = _items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            return;
        }

        var atBottom = Scroller.VerticalOffset >= Scroller.ScrollableHeight - 40;
        _parser!.Feed(lines);
        var parsed = _parser.Items;
        for (var i = 0; i < parsed.Count; i++)
        {
            if (i < _items.Count)
            {
                if (_items[i].Source != parsed[i])
                {
                    _items[i] = new ChatItem(parsed[i]);
                }
            }
            else
            {
                _items.Add(new ChatItem(parsed[i]));
            }
        }
        EmptyText.Visibility = _items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        if (atBottom)
        {
            _ui.TryEnqueue(DispatcherQueuePriority.Low, () => Scroller.ChangeView(null, Scroller.ScrollableHeight, null, disableAnimation: true));
        }
    }

    private void OnInputKeyDown(object sender, KeyRoutedEventArgs e)
    {
        var ctrl = Microsoft.UI.Input.InputKeyboardSource.GetKeyStateForCurrentThread(Windows.System.VirtualKey.Control)
            .HasFlag(Windows.UI.Core.CoreVirtualKeyStates.Down);
        if (e.Key == Windows.System.VirtualKey.Enter && ctrl)
        {
            e.Handled = true;
            Send();
        }
    }

    private void OnSendClick(object sender, RoutedEventArgs e) => Send();

    private void Send()
    {
        var text = InputBox.Text.Trim();
        if (text.Length == 0 || Hosting is null)
        {
            return;
        }
        try
        {
            Hosting.Send(_sessionId, text);
            InputBox.Text = "";
            NoticeBar.IsOpen = false;
            App.MainWindow?.RefreshSidebar();
            Tick();
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception or ArgumentException or InvalidDataException)
        {
            ShowNotice(InfoBarSeverity.Error, "没发出去", ex.Message);
        }
    }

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
        if (_session?.Status is not (SessionStatus.Working or SessionStatus.Waiting) || Hosting?.IsRunning(_sessionId) != true)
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
        return await confirm.ShowAsync() == ContentDialogResult.Primary;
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
                    FontFamily = new Microsoft.UI.Xaml.Media.FontFamily("Cascadia Mono, Consolas"),
                    FontSize = 12,
                    TextWrapping = TextWrapping.Wrap,
                    IsTextSelectionEnabled = true,
                },
            },
            CloseButtonText = "关闭",
        };
        await dialog.ShowAsync();
    }

    private void ShowNotice(InfoBarSeverity severity, string title, string message)
    {
        NoticeBar.Severity = severity;
        NoticeBar.Title = title;
        NoticeBar.Message = message;
        NoticeBar.IsOpen = true;
    }
}
