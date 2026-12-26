using Haiyin.Core.Models;
using Haiyin.Core.Skills;
using Haiyin.Core.Storage;
using Haiyin.Core.WeChat;

namespace Haiyin.App.Services;

/// <summary>收件窗要展示和用到的全部上下文（打开时算好一次）。</summary>
internal sealed record InboxContext(
    string Source,
    string Chat,
    WeChatChatFolder Folder,
    WeChatMeta? Meta,
    WeChatMemory? Memory,
    WeChatSlice Slice,
    IReadOnlyList<Session> Candidates,
    IReadOnlyList<SkillEntry> Skills,
    string? DefaultSkill,
    string DefaultSkillSource,
    SessionTool DefaultTool,
    string? InboxDir)
{
    /// <summary>收件窗顶部的一句摘要。</summary>
    public string Summary
    {
        get
        {
            var count = Meta?.MessageCount ?? Slice.MessageCount;
            var range = WeChatInbox.FormatRange(Slice.Start, Slice.End);
            if (Slice.IsFull)
            {
                var parts = new List<string> { count > 0 ? $"共 {count} 条消息" : "聊天记录" };
                if (range is not null)
                {
                    parts.Add(range);
                }
                if (Folder.Attachments.Count > 0)
                {
                    parts.Add($"{Folder.Attachments.Count} 个附件");
                }
                return (Memory is null ? "首次处理：" : "需要重新整理：") + string.Join(" · ", parts);
            }
            if (!Slice.HasNews)
            {
                return "上次交给 AI 之后没有新内容";
            }
            var news = new List<string>();
            if (count > 0)
            {
                news.Add($"新增 {count} 条消息" + (range is null ? "" : $"（{range}）"));
            }
            if (Slice.NewAttachments.Count > 0)
            {
                news.Add($"{Slice.NewAttachments.Count} 个新附件");
            }
            return string.Join(" · ", news);
        }
    }
}

/// <summary>收件窗里的选择：续聊某个会话，或开新会话（技能 + 工具）。</summary>
internal sealed record InboxChoice(string? ContinueSessionId, string? SkillId, SessionTool Tool);

/// <summary>微信流收件：列聊天、算增量、按选择续聊或开新会话，并更新群名记忆与收件记录。</summary>
internal sealed class InboxService(AppServices services, HaiyinDb db)
{
    private readonly WeChatMemoryStore _memories = new(db);

    public string Root
    {
        get => services.WeChatRoot;
        set
        {
            services.Settings?.Set(SettingKeys.WeChatRoot, value);
            services.ConsolidateWeChatWorkspaces();
        }
    }

    /// <summary>列出微信流根目录里的聊天，带上相对群名记忆的增量（用于红点）。</summary>
    public IReadOnlyList<(WeChatChatFolder Folder, WeChatMemory? Memory, WeChatSlice Slice)> ListChats()
    {
        var memories = _memories.List().ToDictionary(m => m.Chat, StringComparer.Ordinal);
        return WeChatInbox.Scan(Root).Select(f =>
        {
            memories.TryGetValue(f.Chat, out var memory);
            return (f, memory, SliceOf(f, memory));
        }).ToList();
    }

    /// <summary>为一次收件算好上下文：聊天文件夹、增量、同聊天会话、默认技能与工具。</summary>
    public InboxContext Prepare(string chat, WeChatChatFolder folder, InboxRequest? request = null)
    {
        ArgumentNullException.ThrowIfNull(folder);
        var memory = _memories.Get(chat);
        var skills = services.Skills?.List() ?? [];
        var (skill, source) = WeChatInbox.DefaultSkill(request?.Skill, memory, id => skills.Any(s => s.Record.Id == id));
        var candidates = WeChatInbox.SameChatSessions(chat, folder.Directory, memory, services.Sessions?.List() ?? []);
        var tool = SessionTools.TryParse(request?.Agent, out var t) ? t : (candidates.Count > 0 ? candidates[0].Tool : (SessionTool?)null) ?? services.DefaultTool;
        return new InboxContext(request?.Source ?? "wechatflow", chat, folder, request?.Meta, memory, SliceOf(folder, memory),
            candidates, skills, skill, source, tool, request?.InboxDir);
    }

    /// <summary>从 CLI 交来的请求推出聊天文件夹。</summary>
    public static WeChatChatFolder? FolderOf(InboxRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);
        var dir = WeChatInbox.ChatDirectoryOf(request.Files)
            ?? request.Files.Select(f => Directory.Exists(f) ? f : Path.GetDirectoryName(Path.GetFullPath(f))).FirstOrDefault();
        return dir is null ? null : WeChatInbox.Describe(dir);
    }

    public bool IsOnline(string sessionId) => services.Hosting?.IsRunning(sessionId) == true;

    /// <summary>按选择投递：续聊（在线直接投递，离线自动恢复原会话再投递）或开新会话；返回会话 id。</summary>
    public string Execute(InboxContext context, InboxChoice choice)
    {
        ArgumentNullException.ThrowIfNull(context);
        ArgumentNullException.ThrowIfNull(choice);
        var hosting = services.Hosting ?? throw new InvalidOperationException("本地数据不可用，无法开会话");
        string sessionId;
        string mode;
        string? skill;
        string workspace;
        if (choice.ContinueSessionId is { } id)
        {
            var session = services.Sessions?.Get(id) ?? throw new InvalidOperationException("这个会话已经不存在了，请选「开新会话」");
            var prompt = context.Slice.IsFull
                ? WeChatInbox.FirstPrompt(context.Chat, context.Folder, context.Slice, context.Meta, null, session.Cwd)
                : WeChatInbox.ContinuationPrompt(context.Chat, context.Folder, context.Slice, context.Meta, session.Cwd);
            hosting.Send(id, prompt);
            if (session.WechatChatName != context.Chat)
            {
                services.Sessions?.Upsert((services.Sessions.Get(id) ?? session) with { WechatChatName = context.Chat });
            }
            sessionId = id;
            mode = "continue";
            skill = context.Memory?.SkillId;
            workspace = session.Cwd;
        }
        else
        {
            var account = services.DefaultAccountFor(choice.Tool);
            if (services.MissingFor(choice.Tool, account) is { } missing)
            {
                throw new InvalidOperationException(missing);
            }
            var entry = choice.SkillId is null ? null : context.Skills.FirstOrDefault(s => s.Record.Id == choice.SkillId);
            workspace = entry?.Workspace is { } ws && Directory.Exists(ws) ? ws : context.Folder.Directory;
            var full = WeChatInbox.Slice(File.ReadAllBytes(context.Folder.MarkdownPath), null, null, [], context.Folder.Attachments);
            var prompt = WeChatInbox.FirstPrompt(context.Chat, context.Folder, full, context.Meta, choice.SkillId, workspace);
            sessionId = hosting.StartNew(choice.Tool, workspace, prompt, title: $"微信流：{context.Chat}", wechatChat: context.Chat, account: account).Id;
            mode = "new";
            skill = choice.SkillId;
        }

        _memories.Upsert(new WeChatMemory
        {
            Chat = context.Chat,
            SkillId = skill,
            SessionId = sessionId,
            LastFileOffset = context.Slice.NewOffset,
            LastMessageCount = context.Slice.TotalMessages,
            LastFiles = context.Folder.Attachments,
        });
        var skillSource = choice.ContinueSessionId is not null ? null
            : choice.SkillId is null ? "auto"
            : choice.SkillId == context.DefaultSkill ? context.DefaultSkillSource : "picked";
        try
        {
            InboxLog.Append(services.Paths.InboxLog, new InboxLog.Entry(
                context.Source, context.Chat, choice.Tool.ToWire(), context.Folder.AllFiles, DateTimeOffset.Now,
                context.Meta, skill, skillSource, workspace, mode, sessionId));
        }
        catch (IOException)
        {
            // 记录写不进去不影响本次处理。
        }
        return sessionId;
    }

    private static WeChatSlice SliceOf(WeChatChatFolder folder, WeChatMemory? memory)
    {
        byte[] bytes;
        try
        {
            bytes = File.ReadAllBytes(folder.MarkdownPath);
        }
        catch (IOException)
        {
            bytes = [];
        }
        return WeChatInbox.Slice(bytes, memory?.LastFileOffset, memory?.LastMessageCount, memory?.LastFiles ?? [], folder.Attachments);
    }
}
