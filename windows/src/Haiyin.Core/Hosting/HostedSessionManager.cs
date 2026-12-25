using Haiyin.Core.Hooks;
using Haiyin.Core.Accounts;
using Haiyin.Core.Models;
using Haiyin.Core.Pty;
using Haiyin.Core.Roles;
using Haiyin.Core.Setup;
using Haiyin.Core.Storage;
using Haiyin.Core.Transcripts;
using Haiyin.Core.WeChat;

namespace Haiyin.Core.Hosting;

/// <summary>托管会话启动所需的环境（由 App 检测后注入，便于单测替换）。</summary>
/// <param name="WeChatRoot">微信流根目录：工作目录在它下面的会话统一归到「微信流」工作区。</param>
public sealed record HostingEnvironment(string UserProfile, string? ClaudePath, string? AgyPath, string? GitBashPath, string? WeChatRoot = null);

/// <summary>
/// 海印托管会话：用 ConPTY 在后台无黑框跑官方 CLI，把 hook 上报的状态写回 <c>sessions</c> 表。
/// <list type="bullet">
/// <item>状态只认 hooks（<c>HAIYIN_PANE_ID</c> = 海印会话 id），进程退出记为离线；</item>
/// <item>消息经伪终端括号粘贴投递；首条消息等 SessionStart hook 就绪后再发，发后没见 UserPromptSubmit 就补一次回车；</item>
/// <item>海印退出时所有 Job Object 关闭，CLI 进程树一并回收。</item>
/// </list>
/// 事件在后台线程触发，界面需自行切回 UI 线程。
/// </summary>
public sealed class HostedSessionManager : IDisposable
{
    private sealed class Hosted(Session session, ConPtySession pty, double startedEpoch)
    {
        public Session Session { get; set; } = session;
        public ConPtySession Pty { get; } = pty;
        public double StartedEpoch { get; } = startedEpoch;
        public double LastHookEpoch { get; set; }
        /// <summary>刚打断过：Claude 可能把原消息放回了自己的输入框，下次投递前要先清掉。</summary>
        public volatile bool InputMayHoldPrompt;
        /// <summary>CLI 还在启动、尚未送达的首条消息；界面先显示出来。</summary>
        public volatile string? OpeningMessage;
        /// <summary>agy 工作中在内存里记下的排队消息（会话停掉或重置时自动清掉，不留幽灵气泡）。</summary>
        public List<QueuedMessage> PendingInputs { get; } = [];
        /// <summary>刚发出的普通消息等待投递回执确认（确认送达或停掉会话即清）。</summary>
        public volatile PendingSend? ActiveSend;
    }

    private readonly HaiyinPaths _paths;
    private readonly SessionStore _sessions;
    private readonly WorkspaceStore _workspaces;
    private readonly TimeProvider _clock;
    private readonly AgyAccounts? _agyAccounts;
    private readonly Dictionary<string, Hosted> _hosted = new(StringComparer.Ordinal);
    private readonly Lock _gate = new();
    private readonly FileSystemWatcher? _watcher;
    private readonly Timer _poll;
    private readonly PtyAttachServer _attach;
    private int _disposed;

    public HostedSessionManager(HaiyinPaths paths, SessionStore sessions, WorkspaceStore workspaces, Func<HostingEnvironment> environment,
        TimeProvider? clock = null, AgyAccounts? agyAccounts = null)
    {
        _paths = paths ?? throw new ArgumentNullException(nameof(paths));
        _sessions = sessions ?? throw new ArgumentNullException(nameof(sessions));
        _workspaces = workspaces ?? throw new ArgumentNullException(nameof(workspaces));
        Environment = environment ?? throw new ArgumentNullException(nameof(environment));
        _clock = clock ?? TimeProvider.System;
        _agyAccounts = agyAccounts;

        MarkOrphansOffline();
        Directory.CreateDirectory(_paths.HooksState);
        try
        {
            _watcher = new FileSystemWatcher(_paths.HooksState, "*.json") { NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.FileName };
            _watcher.Changed += (_, _) => PollHooks();
            _watcher.Created += (_, _) => PollHooks();
            _watcher.Renamed += (_, _) => PollHooks();
            _watcher.EnableRaisingEvents = true;
        }
        catch (Exception ex) when (ex is IOException or ArgumentException or PlatformNotSupportedException)
        {
            _watcher = null;
        }
        // 文件监视偶尔丢事件，再加一个慢速轮询兜底。
        _poll = new Timer(_ => PollHooks(), null, TimeSpan.FromSeconds(2), TimeSpan.FromSeconds(2));
        // 「在终端打开」：haiyin attach 连到正在跑的伪终端，断开不影响会话
        _attach = new PtyAttachServer(_paths.PtyAttachPipeName, FindRunningPty);
    }

    public Func<HostingEnvironment> Environment { get; }

    /// <summary>某个会话的状态、标题或进程存活变了（参数为海印会话 id）。</summary>
    public event EventHandler<string>? SessionChanged;

    public bool IsRunning(string sessionId)
    {
        lock (_gate)
        {
            return _hosted.TryGetValue(sessionId, out var h) && !h.Pty.HasExited;
        }
    }

    /// <summary>该会话当前是否已有外部终端附着（用于「在终端打开」去重）。</summary>
    public bool HasActiveAttachClient(string sessionId) => _attach.HasActiveClient(sessionId);

    /// <summary>agy 工作中在内存里记下的排队消息快照；离线会话一律返回空。</summary>
    public IReadOnlyList<QueuedMessage> PendingInputs(string sessionId)
    {
        lock (_gate)
        {
            return _hosted.TryGetValue(sessionId, out var h) && !h.Pty.HasExited ? h.PendingInputs.ToList() : [];
        }
    }

    /// <summary>当前正在等待投递回执确认的消息；已确认或离线为 null。</summary>
    public PendingSend? ActivePendingSend(string sessionId)
    {
        lock (_gate)
        {
            return _hosted.TryGetValue(sessionId, out var h) && !h.Pty.HasExited ? h.ActiveSend : null;
        }
    }

    /// <summary>新建会话：确保工作区、（Claude）写目录信任、后台启动 CLI；有开场消息则就绪后投递。</summary>
    /// <param name="title">会话标题；不传则取开场消息开头。</param>
    /// <param name="wechatChat">微信流聊天名（收件开的会话记下来，续聊时排前）。</param>
    /// <param name="role">角色：Claude 作为附加系统提示词，agy 拼进开场消息。</param>
    /// <param name="account">账号名（Claude 副账号或 agy 账号；null 为默认 / 当前登录）。</param>
    /// <param name="model">可选模型名；null 或空白沿用官方 CLI 默认模型。</param>
    public Session StartNew(SessionTool tool, string cwd, string? firstMessage, string? title = null, string? wechatChat = null,
        Role? role = null, string? account = null, string? model = null)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(cwd);
        if (!Directory.Exists(cwd))
        {
            throw new DirectoryNotFoundException($"目录不存在：{cwd}");
        }
        var fullCwd = Path.GetFullPath(cwd);
        if (role is not null && RolePrompt.MissingRules(role, fullCwd, _paths.Rules, Environment().UserProfile) is { Count: > 0 } missing)
        {
            throw new InvalidOperationException($"角色「{role.Name}」的守则文件找不到：{string.Join("、", missing)}。请到「设置 → 角色」里重新添加。");
        }
        // 先校验模型名，免得写入了无用的会话记录再报错
        _ = LaunchPlanner.ValidateModel(model);
        var workspace = EnsureWorkspaceFor(fullCwd);

        var session = _sessions.Upsert(new Session
        {
            Id = Session.NewId(),
            Title = TitleFrom(title ?? firstMessage ?? role?.Name),
            Tool = tool,
            WorkspaceId = workspace.Id,
            Cwd = fullCwd,
            CliSessionId = tool == SessionTool.Claude ? Guid.NewGuid().ToString() : null,
            Status = SessionStatus.Idle,
            WechatChatName = wechatChat,
            RoleId = role?.Id,
            Account = string.IsNullOrWhiteSpace(account) ? null : account,
        });
        try
        {
            if (role is not null && tool == SessionTool.Agy)
            {
                firstMessage = RolePrompt.OpeningMessage(role, firstMessage, fullCwd, _paths.Rules, Environment().UserProfile);
            }
            Launch(session, resume: false, firstMessage, role, model);
        }
        catch
        {
            _sessions.UpdateStatus(session.Id, SessionStatus.Offline);
            throw;
        }
        // 记住这个工作区最近用的工具，下次从这里新建默认选中它
        _workspaces.UpdateLastTool(workspace.Id, tool);
        return _sessions.Get(session.Id) ?? session;
    }

    /// <summary>工作目录归属的工作区（没有就建）；微信流根目录下的聊天目录统一归到「微信流」工作区。</summary>
    public Workspace EnsureWorkspaceFor(string cwd) =>
        WeChatWorkspace.EnsureFor(_workspaces, cwd, Environment().WeChatRoot);

    /// <summary>CLI 还在启动、尚未送达的首条消息；没有则为 null。</summary>
    public string? OpeningMessage(string sessionId)
    {
        lock (_gate)
        {
            return _hosted.TryGetValue(sessionId, out var hosted) && !hosted.Pty.HasExited ? hosted.OpeningMessage : null;
        }
    }

    /// <summary>发消息；会话没在跑就先恢复（Claude --resume / agy --conversation）再投递。</summary>
    public void Send(string sessionId, string text)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(text);
        Hosted? hosted;
        lock (_gate)
        {
            _hosted.TryGetValue(sessionId, out hosted);
        }
        if (hosted is not null && !hosted.Pty.HasExited)
        {
            ClearRestoredPrompt(hosted);
            var isAgyReset = hosted.Session.Tool == SessionTool.Agy && PromptInput.IsResetSlashCommand(text);
            string? agyLogDir = null;
            string? agyLogFile = null;
            string? beforeConvId = null;
            var isSlash = PromptInput.IsSlashCommand(text);
            var isWorking = _sessions.Get(sessionId)?.Status == SessionStatus.Working;
            PendingSend? pendingSend = null;
            double sentEpoch = 0;
            if (isAgyReset)
            {
                agyLogDir = AgyStartupLog.DirectoryFor(Environment().UserProfile);
                var startedUtc = DateTimeOffset.FromUnixTimeMilliseconds((long)(hosted.StartedEpoch * 1000)).UtcDateTime;
                agyLogFile = AgyStartupLog.FindLogFile(agyLogDir, hosted.Pty.ProcessId, startedUtc);
                beforeConvId = (agyLogFile is not null ? AgyStartupLog.LatestConversationId(AgyStartupLog.ReadTail(agyLogFile)) : null)
                    ?? _sessions.Get(sessionId)?.CliSessionId
                    ?? hosted.Session.CliSessionId;
            }
            else if (hosted.Session.Tool == SessionTool.Agy && !isSlash && isWorking)
            {
                // agy 工作中续发不会立刻写 transcript_full.jsonl，先记在内存排队列表里给界面即时展示
                lock (_gate)
                {
                    hosted.PendingInputs.Add(new QueuedMessage(text, _clock.GetUtcNow()));
                }
                Raise(sessionId);
            }
            else if (!isSlash && !isWorking)
            {
                sentEpoch = _clock.GetUtcNow().ToUnixTimeMilliseconds() / 1000.0;
                pendingSend = new PendingSend(Guid.NewGuid().ToString("N"), text, _clock.GetUtcNow(), DeliveryStatus.Sending);
                hosted.ActiveSend = pendingSend;
                Raise(sessionId);
            }

            PromptInput.Send(text, hosted.Pty.Write, Thread.Sleep);
            if (isAgyReset && agyLogDir is not null)
            {
                _ = WatchAgyResetAsync(hosted, agyLogDir, agyLogFile, beforeConvId);
            }
            else if (pendingSend is not null)
            {
                _ = VerifyDeliveryAsync(hosted, pendingSend, sentEpoch);
            }
            if (string.IsNullOrWhiteSpace(hosted.Session.Title) && !isSlash)
            {
                hosted.Session = _sessions.Upsert(hosted.Session with { Title = TitleFrom(text) });
                Raise(sessionId);
            }
            return;
        }
        var session = _sessions.Get(sessionId) ?? throw new InvalidOperationException("会话不存在");
        if (string.IsNullOrWhiteSpace(session.Title))
        {
            session = _sessions.Upsert(session with { Title = TitleFrom(text) });
        }
        Launch(session, resume: !string.IsNullOrWhiteSpace(session.CliSessionId), text);
    }

    /// <summary>恢复离线会话（Claude --resume / agy --conversation），不发消息；已在跑则什么都不做。</summary>
    public void Resume(string sessionId)
    {
        if (IsRunning(sessionId))
        {
            return;
        }
        var session = _sessions.Get(sessionId) ?? throw new InvalidOperationException("会话不存在");
        Launch(session, resume: !string.IsNullOrWhiteSpace(session.CliSessionId), null);
    }

    /// <summary>
    /// 回答 AI 询问（方案 B）：会话正在等待时，先按 Esc 取消终端里的询问弹窗，
    /// 等 hooks 或会话记录确认弹窗已关闭再投递回答；确认不了就报错，不盲发。
    /// </summary>
    public async Task AnswerQuestionAsync(string sessionId, string answer, string? questionCallId)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(answer);
        Hosted? hosted;
        lock (_gate)
        {
            _hosted.TryGetValue(sessionId, out hosted);
        }
        if (hosted is null || hosted.Pty.HasExited)
        {
            throw new InvalidOperationException("会话没在运行，询问已失效；请直接发消息说明你的选择。");
        }
        var session = _sessions.Get(sessionId) ?? throw new InvalidOperationException("会话不存在");
        if (session.Status == SessionStatus.Waiting)
        {
            var startEpoch = _clock.GetUtcNow().ToUnixTimeMilliseconds() / 1000.0;
            var transcript = TranscriptLocator.Resolve(session, Environment().UserProfile) is { } path ? new TranscriptTail(path) : null;
            var parser = new TranscriptParser(session.Tool);
            transcript?.ReadNewLines().ToList().ForEach(parser.Feed);

            bool Dismissed()
            {
                var latest = HookStore.LatestForPane(HookStore.LoadStates(_paths), sessionId);
                if (latest is not null && latest.UpdatedAtEpoch >= startEpoch &&
                    (latest.State != HookState.Waiting || latest.Event is "PostToolUse" or "Stop" or "StopFailure" or "UserPromptSubmit"))
                {
                    return true;
                }
                if (questionCallId is null || transcript is null)
                {
                    return false;
                }
                parser.Feed(transcript.ReadNewLines());
                return parser.Items.Any(i => i.ToolCallId == questionCallId && i.Question?.IsResolved == true);
            }

            var options = session.Tool == SessionTool.Claude ? PromptCancelOptions.Claude : PromptCancelOptions.Agy;
            if (!await PromptCanceller.CancelAsync(hosted.Pty.SendEscape, Dismissed, options, _clock).ConfigureAwait(false))
            {
                throw new InvalidOperationException(PromptCanceller.TimeoutMessage);
            }
        }
        hosted.Pty.SendPaste(answer);
    }

    /// <summary>某个托管会话本次启动后最新的 hook 快照（「正在做什么」条用）。</summary>
    public HookStateRecord? LatestHook(string sessionId)
    {
        Hosted? hosted;
        lock (_gate)
        {
            _hosted.TryGetValue(sessionId, out hosted);
        }
        if (hosted is null)
        {
            return null;
        }
        var latest = HookStore.LatestForPane(HookStore.LoadStates(_paths), sessionId);
        return latest is not null && latest.UpdatedAtEpoch >= hosted.StartedEpoch - 2 ? latest : null;
    }

    /// <summary>按 Esc 打断当前生成：只在进程在跑且 AI 正在工作时发送，否则忽略。返回是否发出。</summary>
    public bool SendEscape(string sessionId)
    {
        Hosted? hosted;
        lock (_gate)
        {
            _hosted.TryGetValue(sessionId, out hosted);
        }
        if (hosted is null || hosted.Pty.HasExited || _sessions.Get(sessionId) is not { Status: SessionStatus.Working } session)
        {
            return false;
        }
        var probe = session.Tool == SessionTool.Claude && TranscriptLocator.Resolve(session, Environment().UserProfile) is { } path
            ? new InterruptProbe(path)
            : null;
        try
        {
            hosted.Pty.SendEscape();
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException)
        {
            // 刚好退出了（ObjectDisposedException 也属于 InvalidOperationException）
            return false;
        }
        if (probe is not null)
        {
            hosted.InputMayHoldPrompt = true;
            _ = SettleInterruptAsync(hosted, probe, _clock.GetUtcNow().ToUnixTimeMilliseconds() / 1000.0);
        }
        return true;
    }

    /// <summary>
    /// Claude 被打断时不触发 Stop hook，状态会一直停在「工作中」：等会话文件里出现打断标记后置为空闲。
    /// 还没输出就被打断时，Claude 会撤回这一轮、把原消息放回输入框，也不写标记：3 秒没有任何输出就按这种情况处理。
    /// 期间若有更新的 hook（比如又开始了一轮），以 hook 为准。
    /// </summary>
    private async Task SettleInterruptAsync(Hosted hosted, InterruptProbe probe, double sentEpoch)
    {
        var id = hosted.Session.Id;
        for (var i = 0; i < 75 && Volatile.Read(ref _disposed) == 0 && !hosted.Pty.HasExited; i++)
        {
            await Task.Delay(200).ConfigureAwait(false);
            var outcome = probe.Check();
            if (outcome == InterruptOutcome.Interrupted)
            {
                hosted.InputMayHoldPrompt = false;
            }
            else if (outcome == InterruptOutcome.Output || i < 14)
            {
                continue;
            }
            // 先收下打断前后刚落盘的 hook，免得随后的轮询又把状态改回「工作中」
            await Task.Delay(300).ConfigureAwait(false);
            PollHooks();
            var newTurn = LatestHook(id) is { Event: "UserPromptSubmit" } hook && hook.UpdatedAtEpoch > sentEpoch;
            if (!newTurn && !hosted.Pty.HasExited && _sessions.Get(id)?.Status == SessionStatus.Working)
            {
                _sessions.UpdateStatus(id, SessionStatus.Idle);
                Raise(id);
            }
            return;
        }
    }

    /// <summary>
    /// 清掉 Claude 放回输入框的旧消息，否则会和新消息拼在一起发出去。用一次 Ctrl+C：有字就清空，没字只是一句提示（连按两次才退出）。
    /// </summary>
    private static void ClearRestoredPrompt(Hosted hosted)
    {
        if (!hosted.InputMayHoldPrompt)
        {
            return;
        }
        hosted.InputMayHoldPrompt = false;
        hosted.Pty.SendInterrupt();
        Thread.Sleep(250);
    }

    private ConPtySession? FindRunningPty(string sessionId)
    {
        lock (_gate)
        {
            return _hosted.TryGetValue(sessionId, out var h) && !h.Pty.HasExited ? h.Pty : null;
        }
    }

    /// <summary>结束会话进程（可之后再恢复）。</summary>
    public void Stop(string sessionId)
    {
        Hosted? hosted;
        lock (_gate)
        {
            _hosted.Remove(sessionId, out hosted);
        }
        hosted?.Pty.Dispose();
        _sessions.UpdateStatus(sessionId, SessionStatus.Offline);
        Raise(sessionId);
    }

    /// <summary>改会话标题（同步托管中的缓存，免得发消息时又按消息开头覆盖）。空标题忽略。</summary>
    public bool Rename(string sessionId, string title)
    {
        var trimmed = ConPtySession.OneLine(title ?? "").Trim();
        if (trimmed.Length == 0 || !_sessions.UpdateTitle(sessionId, trimmed))
        {
            return false;
        }
        lock (_gate)
        {
            if (_hosted.TryGetValue(sessionId, out var h))
            {
                h.Session = h.Session with { Title = trimmed };
            }
        }
        Raise(sessionId);
        return true;
    }

    /// <summary>从列表移除离线会话：只删 <c>sessions</c> 记录，不碰 CLI 的会话文件。在线会话不删，返回 false。</summary>
    public bool Remove(string sessionId)
    {
        if (IsRunning(sessionId) || _sessions.Get(sessionId) is not { IsOnline: false })
        {
            return false;
        }
        var removed = _sessions.Delete(sessionId);
        if (removed)
        {
            Raise(sessionId);
        }
        return removed;
    }

    /// <summary>正在跑且 AI 在忙（working / waiting）的会话数（关窗前确认用）。</summary>
    public int BusyCount()
    {
        List<string> ids;
        lock (_gate)
        {
            ids = _hosted.Where(p => !p.Value.Pty.HasExited).Select(p => p.Key).ToList();
        }
        return ids.Count(id => _sessions.Get(id)?.Status is SessionStatus.Working or SessionStatus.Waiting);
    }

    /// <summary>正在跑的会话数。</summary>
    public int RunningCount()
    {
        lock (_gate)
        {
            return _hosted.Values.Count(h => !h.Pty.HasExited);
        }
    }

    /// <summary>正在跑的指定工具的会话数。</summary>
    public int RunningCount(SessionTool tool)
    {
        lock (_gate)
        {
            return _hosted.Values.Count(h => !h.Pty.HasExited && h.Session.Tool == tool);
        }
    }

    /// <summary>结束全部托管会话（导入数据库前用）。</summary>
    public void StopAll()
    {
        List<string> ids;
        lock (_gate)
        {
            ids = _hosted.Keys.ToList();
        }
        foreach (var id in ids)
        {
            Stop(id);
        }
    }

    /// <summary>最近一段终端输出（去掉控制序列），仅供排错。</summary>
    public string RecentOutput(string sessionId)
    {
        lock (_gate)
        {
            return _hosted.TryGetValue(sessionId, out var h) ? h.Pty.RecentOutputText() : "";
        }
    }

    /// <summary>读 hook 快照，把属于托管会话的最新状态写回会话表。</summary>
    public void PollHooks()
    {
        if (Volatile.Read(ref _disposed) != 0)
        {
            return;
        }
        List<Hosted> hosted;
        lock (_gate)
        {
            hosted = _hosted.Values.ToList();
        }
        if (hosted.Count == 0)
        {
            return;
        }
        var records = HookStore.LoadStates(_paths);
        foreach (var h in hosted)
        {
            var latest = HookStore.LatestForPane(records, h.Session.Id);
            if (latest is null || latest.UpdatedAtEpoch <= h.LastHookEpoch || latest.UpdatedAtEpoch < h.StartedEpoch - 2 || h.Pty.HasExited)
            {
                continue;
            }
            h.LastHookEpoch = latest.UpdatedAtEpoch;
            if (latest.Event is "UserPromptSubmit" or "PreInvocation")
            {
                // 又提交了新的一轮（比如在附着的终端里），输入框已经空了，同时清掉正在确认中的发送态
                h.InputMayHoldPrompt = false;
                h.ActiveSend = null;
            }
            var current = _sessions.Get(h.Session.Id);
            if (current is null)
            {
                continue;
            }
            var updated = current with
            {
                Status = latest.State.ToSessionStatus(),
                CliSessionId = latest.SessionId,
                TranscriptPath = latest.TranscriptPath ?? current.TranscriptPath,
                Title = string.IsNullOrWhiteSpace(current.Title) ? TitleFrom(latest.LastPrompt) : current.Title,
            };
            if (updated.Status is SessionStatus.Idle or SessionStatus.Done or SessionStatus.Error)
            {
                lock (_gate)
                {
                    h.PendingInputs.Clear();
                }
            }
            if (updated != current)
            {
                h.Session = _sessions.Upsert(updated);
                Raise(h.Session.Id);
            }
        }
    }

    /// <summary>换会话账号（Claude 副账号或 agy 账号；null = 主账号 / 当前登录）：正在跑的先结束，下次发消息用新账号接着聊。</summary>
    public void ChangeAccount(string sessionId, string? account)
    {
        Stop(sessionId);
        _sessions.UpdateAccount(sessionId, account);
        Raise(sessionId);
    }

    /// <summary>合成附加系统提示词文件。恢复会话时沿用新建时那份：角色之后改了或删了，不影响已有会话。</summary>
    private string? SystemPromptFile(Session session, bool resume, Role? role)
    {
        var path = Path.Combine(_paths.RolePrompts, session.Id + ".md");
        if (resume)
        {
            return File.Exists(path) ? path : null;
        }
        if (role is null || RolePrompt.SystemPrompt(role, session.Cwd, _paths.Rules, Environment().UserProfile) is not { } text)
        {
            return null;
        }
        Directory.CreateDirectory(_paths.RolePrompts);
        File.WriteAllText(path, text);
        return path;
    }

    /// <summary>agy 没信任过这个目录时，写一份只给本次会话用的设置，免得弹窗吃掉首条消息。</summary>
    private string? AgySettingsFile(Session session, string userProfile)
    {
        if (AgyWorkspaceTrust.SessionSettings(AgyWorkspaceTrust.SettingsPath(userProfile), session.Cwd) is not { } json)
        {
            return null;
        }
        Directory.CreateDirectory(_paths.AgySettings);
        var path = Path.Combine(_paths.AgySettings, session.Id + ".json");
        File.WriteAllText(path, json);
        return path;
    }

    private void Launch(Session session, bool resume, string? firstMessage, Role? role = null, string? model = null)
    {
        var env = Environment();
        LaunchPlan plan;
        AgyAccounts? agyAccounts = null;
        AgyAccounts.SwitchLock? agyLock = null;
        if (session.Tool == SessionTool.Claude)
        {
            var claude = env.ClaudePath ?? throw new InvalidOperationException("没有找到 Claude Code，请先在「设置 → 权限与工具」里安装。");
            // 站长授权特例：只写 projects[目录].hasTrustDialogAccepted = true，否则后台托管会卡在信任确认。
            var accounts = new ClaudeAccounts(_paths, env.UserProfile);
            if (session.Account is { } account)
            {
                accounts.Prepare(account);
            }
            ClaudeWorkspaceTrust.EnsureTrusted(accounts.ConfigPath(session.Account), session.Cwd);
            plan = LaunchPlanner.Claude(claude, session.Id, session.CliSessionId ?? Guid.NewGuid().ToString(), resume, env.GitBashPath,
                session.Account is null ? null : accounts.DirectoryOf(session.Account), SystemPromptFile(session, resume, role), model);
        }
        else
        {
            var agy = env.AgyPath ?? throw new InvalidOperationException("没有找到 agy，请先在「设置 → 权限与工具」里安装。");
            var hasAccount = !string.IsNullOrWhiteSpace(session.Account);
            plan = LaunchPlanner.Agy(agy, session.Id, resume ? session.CliSessionId : null,
                AgySettingsFile(session, env.UserProfile), noServer: hasAccount, model: model);
            if (hasAccount)
            {
                agyAccounts = _agyAccounts ?? new AgyAccounts(_paths, env.UserProfile, new WindowsCredentialStore(), _clock);
                agyLock = agyAccounts.AcquireLock(forOwner: session.Account);
                try
                {
                    agyAccounts.Activate(session.Account!);
                }
                catch
                {
                    agyLock.Dispose();
                    throw;
                }
            }
        }

        var startedEpoch = _clock.GetUtcNow().ToUnixTimeMilliseconds() / 1000.0;
        ConPtySession pty;
        try
        {
            pty = ConPtySession.Start(new ConPtyStartInfo
            {
                FileName = plan.FileName,
                Arguments = plan.Arguments,
                WorkingDirectory = session.Cwd,
                Environment = plan.Environment,
            });
            // agy 进程拉起后再写 6 秒租约并放锁，避免后一个不同账号提前覆写本机登录
            agyAccounts?.SetLease(owner: session.Account);
        }
        finally
        {
            agyLock?.Dispose();
        }
        var hosted = new Hosted(session, pty, startedEpoch)
        {
            OpeningMessage = string.IsNullOrWhiteSpace(firstMessage) ? null : firstMessage,
        };
        lock (_gate)
        {
            if (_hosted.Remove(session.Id, out var old))
            {
                old.Pty.Dispose();
            }
            _hosted[session.Id] = hosted;
        }
        _sessions.UpdateStatus(session.Id, SessionStatus.Idle);
        _ = pty.Exited.ContinueWith(_ => OnExited(hosted), TaskScheduler.Default);
        Raise(session.Id);

        if (!string.IsNullOrWhiteSpace(firstMessage))
        {
            _ = DeliverWhenReadyAsync(hosted, firstMessage);
        }
    }

    /// <summary>等会话就绪（Claude 看 SessionStart hook，agy 看启动日志）再投递；投递后没见到提交就补一次回车。</summary>
    private async Task DeliverWhenReadyAsync(Hosted hosted, string text)
    {
        try
        {
            var ready = await WaitForHookAsync(hosted, hosted.StartedEpoch - 1, r => true, TimeSpan.FromSeconds(45), AgyReady(hosted)).ConfigureAwait(false);
            if (hosted.Pty.HasExited)
            {
                return;
            }
            // 就绪后输入框还要一点时间渲染；一直没等到就绪信号时多等一会儿。
            await Task.Delay(ready ? TimeSpan.FromSeconds(1) : TimeSpan.FromSeconds(3)).ConfigureAwait(false);
            var sentEpoch = _clock.GetUtcNow().ToUnixTimeMilliseconds() / 1000.0;
            PromptInput.Send(text, hosted.Pty.Write, Thread.Sleep);
            if (!PromptInput.ShouldConfirmSubmit(text))
            {
                return;
            }
            var submitted = await WaitForHookAsync(hosted, sentEpoch - 0.5,
                r => r.Event is "UserPromptSubmit" or "PreInvocation" or "PreToolUse" or "Stop", TimeSpan.FromSeconds(10)).ConfigureAwait(false);
            if (!submitted && !hosted.Pty.HasExited)
            {
                hosted.Pty.Write("\r");
            }
        }
        catch (InvalidOperationException)
        {
            // 会话已结束。
        }
        finally
        {
            hosted.OpeningMessage = null;
            Raise(hosted.Session.Id);
        }
    }

    /// <summary>
    /// agy 执行 /clear / /new / /reset 后立即在后台切到新会话但不发 SessionStart hook；
    /// 在 3 秒内按 100ms 轮询该进程日志尾部，一捕到新会话 ID 就立刻换绑并通知界面清屏。
    /// </summary>
    private async Task WatchAgyResetAsync(Hosted hosted, string logDirectory, string? logFile, string? beforeConvId)
    {
        var startedUtc = DateTimeOffset.FromUnixTimeMilliseconds((long)(hosted.StartedEpoch * 1000)).UtcDateTime;
        var deadline = _clock.GetUtcNow() + TimeSpan.FromSeconds(3);
        while (_clock.GetUtcNow() < deadline && !hosted.Pty.HasExited && Volatile.Read(ref _disposed) == 0)
        {
            logFile ??= AgyStartupLog.FindLogFile(logDirectory, hosted.Pty.ProcessId, startedUtc);
            if (logFile is not null
                && AgyStartupLog.LatestConversationId(AgyStartupLog.ReadTail(logFile)) is { } nextId
                && !string.Equals(nextId, beforeConvId, StringComparison.Ordinal))
            {
                RebindAgyConversation(hosted, nextId);
                return;
            }
            try
            {
                await Task.Delay(TimeSpan.FromMilliseconds(100), _clock).ConfigureAwait(false);
            }
            catch (ObjectDisposedException)
            {
                return;
            }
        }
    }

    internal bool RebindAgyConversation(string sessionId, string newConversationId)
    {
        Hosted? hosted;
        lock (_gate)
        {
            _hosted.TryGetValue(sessionId, out hosted);
        }
        if (hosted is null || hosted.Pty.HasExited)
        {
            return false;
        }
        RebindAgyConversation(hosted, newConversationId);
        return true;
    }

    private void RebindAgyConversation(Hosted hosted, string newConversationId)
    {
        var current = _sessions.Get(hosted.Session.Id) ?? hosted.Session;
        var updated = current with
        {
            CliSessionId = newConversationId,
            TranscriptPath = TranscriptLocator.AgyTranscriptPath(Environment().UserProfile, newConversationId),
            Status = SessionStatus.Idle,
        };
        hosted.LastHookEpoch = _clock.GetUtcNow().ToUnixTimeMilliseconds() / 1000.0;
        hosted.ActiveSend = null;
        lock (_gate)
        {
            hosted.PendingInputs.Clear();
        }
        hosted.Session = _sessions.Upsert(updated);
        Raise(hosted.Session.Id);
    }

    /// <summary>
    /// 投递回执确认：轮询 hooks 与 agy 日志确认消息已送达；2.5 秒仍无动静时补按一次回车（斜杠命令不补）；
    /// 6 秒仍未确认则标为 Unconfirmed 提示用户，避免静默吞消息。
    /// </summary>
    private async Task VerifyDeliveryAsync(Hosted hosted, PendingSend send, double sentEpoch)
    {
        var fingerprint = DeliveryVerifier.Fingerprint(send.Text);
        var agyLogDir = hosted.Session.Tool == SessionTool.Agy ? AgyStartupLog.DirectoryFor(Environment().UserProfile) : null;
        var startedUtc = DateTimeOffset.FromUnixTimeMilliseconds((long)(hosted.StartedEpoch * 1000)).UtcDateTime;
        string? agyLogFile = null;
        var retriedEnter = false;
        var retryAt = _clock.GetUtcNow() + TimeSpan.FromMilliseconds(2500);
        var deadline = _clock.GetUtcNow() + TimeSpan.FromSeconds(6);

        while (_clock.GetUtcNow() < deadline && !hosted.Pty.HasExited && Volatile.Read(ref _disposed) == 0)
        {
            if (hosted.ActiveSend?.Id != send.Id)
            {
                return;
            }
            var outcome = DeliveryVerifier.CheckHooks(HookStore.LoadStates(_paths), hosted.Session.Tool, hosted.Session.Id, sentEpoch, fingerprint);
            if (outcome != DeliveryProbeOutcome.Pending)
            {
                hosted.ActiveSend = null;
                Raise(hosted.Session.Id);
                return;
            }
            if (agyLogDir is not null)
            {
                agyLogFile ??= AgyStartupLog.FindLogFile(agyLogDir, hosted.Pty.ProcessId, startedUtc);
                if (agyLogFile is not null && DeliveryVerifier.CheckAgyLog(AgyStartupLog.ReadTail(agyLogFile), send.Text))
                {
                    hosted.ActiveSend = null;
                    Raise(hosted.Session.Id);
                    return;
                }
            }
            if (!retriedEnter && _clock.GetUtcNow() >= retryAt && PromptInput.ShouldConfirmSubmit(send.Text))
            {
                retriedEnter = true;
                try
                {
                    hosted.Pty.Write("\r");
                }
                catch (InvalidOperationException)
                {
                    return;
                }
            }
            try
            {
                await Task.Delay(TimeSpan.FromMilliseconds(200), _clock).ConfigureAwait(false);
            }
            catch (ObjectDisposedException)
            {
                return;
            }
        }
        if (hosted.ActiveSend?.Id == send.Id && !hosted.Pty.HasExited && Volatile.Read(ref _disposed) == 0)
        {
            hosted.ActiveSend = send with { Status = DeliveryStatus.Unconfirmed };
            Raise(hosted.Session.Id);
        }
    }

    private Func<bool>? AgyReady(Hosted hosted)
    {
        if (hosted.Session.Tool != SessionTool.Agy)
        {
            return null;
        }
        var directory = AgyStartupLog.DirectoryFor(Environment().UserProfile);
        var started = DateTimeOffset.FromUnixTimeMilliseconds((long)(hosted.StartedEpoch * 1000)).UtcDateTime;
        return () => AgyStartupLog.IsReady(directory, hosted.Pty.ProcessId, started);
    }

    private async Task<bool> WaitForHookAsync(Hosted hosted, double afterEpoch, Func<HookStateRecord, bool> match, TimeSpan timeout, Func<bool>? orReady = null)
    {
        var deadline = _clock.GetUtcNow() + timeout;
        while (_clock.GetUtcNow() < deadline && !hosted.Pty.HasExited && Volatile.Read(ref _disposed) == 0)
        {
            var hit = HookStore.LoadStates(_paths)
                .Where(r => r.PaneId == hosted.Session.Id && r.UpdatedAtEpoch >= afterEpoch)
                .Any(match);
            if (hit || orReady?.Invoke() == true)
            {
                return true;
            }
            await Task.Delay(200).ConfigureAwait(false);
        }
        return false;
    }

    private void OnExited(Hosted hosted)
    {
        bool current;
        lock (_gate)
        {
            current = _hosted.TryGetValue(hosted.Session.Id, out var h) && ReferenceEquals(h, hosted);
            if (current)
            {
                _hosted.Remove(hosted.Session.Id);
            }
        }
        if (current && Volatile.Read(ref _disposed) == 0)
        {
            _sessions.UpdateStatus(hosted.Session.Id, SessionStatus.Offline);
            hosted.Pty.Dispose();
            Raise(hosted.Session.Id);
        }
    }

    /// <summary>上次海印退出时 CLI 已被 Job Object 回收，残留的在线状态一律改为离线。</summary>
    private void MarkOrphansOffline()
    {
        foreach (var s in _sessions.List().Where(s => s.IsOnline))
        {
            _sessions.UpdateStatus(s.Id, SessionStatus.Offline);
        }
    }

    internal static string TitleFrom(string? text)
    {
        var flat = ConPtySession.OneLine(text ?? "").Trim();
        return flat.Length <= 30 ? flat : string.Concat(flat.AsSpan(0, 30), "…");
    }

    private void Raise(string sessionId) => SessionChanged?.Invoke(this, sessionId);

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }
        _poll.Dispose();
        _attach.Dispose();
        _watcher?.Dispose();
        List<Hosted> all;
        lock (_gate)
        {
            all = _hosted.Values.ToList();
            _hosted.Clear();
        }
        foreach (var h in all)
        {
            h.Pty.Dispose();
            _sessions.UpdateStatus(h.Session.Id, SessionStatus.Offline);
        }
    }
}
