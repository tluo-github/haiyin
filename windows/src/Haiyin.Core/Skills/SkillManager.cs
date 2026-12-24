using Haiyin.Core.Storage;

namespace Haiyin.Core.Skills;

/// <summary>某个 CLI 技能目录里，这个技能的链接情况。</summary>
public enum SkillLinkState
{
    /// <summary>有效：是指向技能源文件夹的目录联接。</summary>
    Linked,
    /// <summary>还没有链接。</summary>
    Missing,
    /// <summary>位置被占用（真实文件夹或指向别处的链接），海印不动它。</summary>
    Conflict,
}

public sealed record SkillLinkTarget(string Label, string Directory);

public sealed record SkillLinkStatus(SkillLinkTarget Target, string LinkPath, SkillLinkState State);

/// <summary>技能列表一项：登记信息 + 源文件夹是否还在 + 各家 CLI 的链接状态。</summary>
public sealed record SkillEntry(SkillRecord Record, bool SourceExists, SkillInfo? Info, IReadOnlyList<SkillLinkStatus> Links)
{
    public string? Workspace => Info?.Workspace;
}

/// <summary>
/// 技能登记与分发：登记含 <c>SKILL.md</c> 的文件夹到 <c>skills</c> 表，并用目录联接（免管理员）
/// 分发到 <c>%USERPROFILE%\.claude\skills\&lt;id&gt;</c> 与 <c>%USERPROFILE%\.agents\skills\&lt;id&gt;</c>。
/// 位置被别的东西占着时只报告冲突，不覆盖；移除时只删海印建的联接，源文件夹里的文件绝不动。
/// </summary>
public sealed class SkillManager(SkillStore store, IReadOnlyList<SkillLinkTarget> targets)
{
    private readonly SkillStore _store = store ?? throw new ArgumentNullException(nameof(store));

    public IReadOnlyList<SkillLinkTarget> Targets { get; } = targets ?? throw new ArgumentNullException(nameof(targets));

    public static IReadOnlyList<SkillLinkTarget> DefaultTargets(string userProfile) =>
    [
        new("Claude Code", Path.Combine(userProfile, ".claude", "skills")),
        new("agy", Path.Combine(userProfile, ".agents", "skills")),
    ];

    /// <summary>登记一个技能文件夹并建立链接；没有 SKILL.md 时报错。</summary>
    public SkillEntry Register(string folder)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(folder);
        var source = Path.TrimEndingDirectorySeparator(Path.GetFullPath(folder));
        var info = SkillMarkdown.ParseFile(Path.Combine(source, SkillMarkdown.FileName))
            ?? throw new FileNotFoundException($"这个文件夹里没有 {SkillMarkdown.FileName}：{source}");
        var id = SkillMarkdown.SkillId(info, source);
        if (_store.Get(id) is { } existing && !string.Equals(existing.Path, source, StringComparison.OrdinalIgnoreCase) && Directory.Exists(existing.Path))
        {
            throw new InvalidOperationException($"已有同名技能「{id}」登记在 {existing.Path}，请先移除它或改名。");
        }
        _store.Upsert(new SkillRecord
        {
            Id = id,
            Name = info.DisplayName ?? info.Name ?? id,
            Path = source,
            Description = info.Description ?? "",
        });
        Link(id);
        return Describe(_store.Get(id)!);
    }

    /// <summary>给已登记技能补建缺失的链接（冲突的不动），返回最新状态。</summary>
    public SkillEntry Link(string id)
    {
        var record = _store.Get(id) ?? throw new InvalidOperationException($"技能不存在：{id}");
        if (Directory.Exists(record.Path))
        {
            foreach (var status in LinkStatuses(record))
            {
                if (status.State == SkillLinkState.Missing)
                {
                    Junction.Create(status.LinkPath, record.Path);
                }
            }
        }
        return Describe(record);
    }

    /// <summary>移除技能：只删指向本技能源文件夹的联接，再删登记。</summary>
    public void Unregister(string id)
    {
        if (_store.Get(id) is not { } record)
        {
            return;
        }
        foreach (var status in LinkStatuses(record).Where(s => s.State == SkillLinkState.Linked))
        {
            Junction.Remove(status.LinkPath);
        }
        _store.Delete(id);
    }

    public IReadOnlyList<SkillEntry> List() => _store.List().Select(Describe).ToList();

    public SkillEntry Describe(SkillRecord record)
    {
        ArgumentNullException.ThrowIfNull(record);
        var exists = Directory.Exists(record.Path);
        var info = exists ? SkillMarkdown.ParseFile(Path.Combine(record.Path, SkillMarkdown.FileName)) : null;
        return new SkillEntry(record, exists, info, LinkStatuses(record));
    }

    private List<SkillLinkStatus> LinkStatuses(SkillRecord record) => Targets.Select(t =>
    {
        var link = Path.Combine(t.Directory, record.Id);
        SkillLinkState state;
        if (Junction.PointsTo(link, record.Path))
        {
            state = SkillLinkState.Linked;
        }
        else if (Directory.Exists(link) || File.Exists(link) || Junction.IsLink(link))
        {
            state = SkillLinkState.Conflict;
        }
        else
        {
            state = SkillLinkState.Missing;
        }
        return new SkillLinkStatus(t, link, state);
    }).ToList();
}
