using System.Text;

namespace Haiyin.Core.Hooks;

/// <summary>
/// Claude Code 步骤清单提醒开关（W23，对齐 Mac 端）：
/// 开启时仅向 <c>%USERPROFILE%\.claude\CLAUDE.md</c> 合并写入带 <c>&lt;!-- haiyin:steps --&gt;</c> 标记的一段；
/// 关闭时只删这一段，完整保留用户原有内容，重复开关幂等。
/// </summary>
public static class StepChecklist
{
    public const string StartMarker = "<!-- haiyin:steps -->";
    public const string EndMarker = "<!-- /haiyin:steps -->";

    public const string Block =
        StartMarker + "\n" +
        "# 步骤清单\n\n" +
        "多步骤的活（3 步及以上）开工前先用 TaskCreate 列出步骤（标题用中文），做的过程中用 TaskUpdate 更新状态（开始做标 in_progress，做完标 completed）。海印会把它显示成进度条。\n" +
        EndMarker;

    public static string ClaudeMdPath(string userProfile)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(userProfile);
        return Path.Combine(userProfile, ".claude", "CLAUDE.md");
    }

    public static bool IsEnabledInText(string? content)
    {
        if (string.IsNullOrEmpty(content))
        {
            return false;
        }
        var start = content.IndexOf(StartMarker, StringComparison.Ordinal);
        return start >= 0 && content.IndexOf(EndMarker, start + StartMarker.Length, StringComparison.Ordinal) >= 0;
    }

    public static bool IsEnabled(string path)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        return File.Exists(path) && IsEnabledInText(File.ReadAllText(path, Encoding.UTF8));
    }

    /// <summary>纯文本变换：按 <paramref name="enabled"/> 合并追加或仅删除海印标记段，保留其余用户内容。</summary>
    public static string Apply(string? content, bool enabled)
    {
        var original = content ?? "";
        var eol = original.Contains("\r\n", StringComparison.Ordinal) ? "\r\n" : "\n";
        var normalized = original.Replace("\r\n", "\n", StringComparison.Ordinal);
        var stripped = StripAll(normalized);

        if (!enabled)
        {
            if (stripped.Length == 0)
            {
                return "";
            }
            var result = stripped.EndsWith('\n') ? stripped : stripped + "\n";
            return eol == "\n" ? result : result.Replace("\n", eol, StringComparison.Ordinal);
        }

        var merged = stripped.Length == 0
            ? Block + "\n"
            : stripped.TrimEnd('\n') + "\n\n" + Block + "\n";
        return eol == "\n" ? merged : merged.Replace("\n", eol, StringComparison.Ordinal);
    }

    /// <summary>将开关状态原子写入指定 <c>CLAUDE.md</c>；若关闭且文件原本不存在则什么都不做。</summary>
    public static void SetEnabled(string path, bool enabled)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(path);
        var exists = File.Exists(path);
        if (!exists && !enabled)
        {
            return;
        }
        var current = exists ? File.ReadAllText(path, Encoding.UTF8) : "";
        var updated = Apply(current, enabled);
        if (exists && string.Equals(current, updated, StringComparison.Ordinal))
        {
            return;
        }
        var dir = Path.GetDirectoryName(path);
        if (!string.IsNullOrEmpty(dir))
        {
            Directory.CreateDirectory(dir);
        }
        var tmp = Path.Combine(dir ?? ".", $".{Path.GetFileName(path)}.{Guid.NewGuid():N}.tmp");
        try
        {
            File.WriteAllText(tmp, updated, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
            File.Move(tmp, path, overwrite: true);
        }
        catch
        {
            if (File.Exists(tmp))
            {
                File.Delete(tmp);
            }
            throw;
        }
    }

    private static string StripAll(string text)
    {
        var current = text;
        while (true)
        {
            var start = current.IndexOf(StartMarker, StringComparison.Ordinal);
            if (start < 0)
            {
                break;
            }
            var end = current.IndexOf(EndMarker, start + StartMarker.Length, StringComparison.Ordinal);
            if (end < 0)
            {
                break;
            }
            var afterEnd = end + EndMarker.Length;
            // 把标记段紧邻的多余空行一并收干净，不破坏用户原有段落
            var before = current[..start];
            var after = current[afterEnd..];
            if (after.StartsWith('\n'))
            {
                after = after[1..];
            }
            if (before.Length == 0)
            {
                current = after.TrimStart('\n');
            }
            else if (after.Length == 0)
            {
                var trimmedBefore = before.TrimEnd('\n');
                current = trimmedBefore.Length == 0 ? "" : trimmedBefore + "\n";
            }
            else
            {
                current = before.TrimEnd('\n') + "\n\n" + after.TrimStart('\n');
            }
        }
        return current;
    }
}
