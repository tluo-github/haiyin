using System.Text.Json;
using Haiyin.Core.Hooks;
using Haiyin.Core.Models;

namespace Haiyin.Core.Setup;

public sealed record CliToolInfo(SessionTool Tool, string? Path, string? Version)
{
    public bool Installed => Path is not null;
}

/// <summary><c>claude auth status</c> 的结果（只取是否登录与登录方式，不读也不存任何凭据）。</summary>
public sealed record ClaudeAuthInfo(bool LoggedIn, string? AuthMethod, string? Email = null, string? Plan = null);

public sealed record CliEnvironmentReport(
    CliToolInfo Claude,
    CliToolInfo Agy,
    string? GitBashPath,
    ClaudeAuthInfo? ClaudeAuth,
    HookTargetStatus ClaudeHooks,
    HookTargetStatus AgyHooks)
{
    /// <summary>Claude Code 可以直接在海印里对话：已安装、有 Git Bash、已登录、hooks 已接入。</summary>
    public bool ClaudeReady => Claude.Installed && GitBashPath is not null && ClaudeAuth?.LoggedIn == true && ClaudeHooks.Installed;

    public bool AgyReady => Agy.Installed && AgyHooks.Installed;
}

/// <summary>
/// 检测本机官方 AI CLI：Claude Code（<c>claude.exe</c> / <c>claude.cmd</c> + Git Bash）与 agy，
/// 读版本与 Claude 登录状态、hooks 接入状态。只读检测，不改任何配置。
/// </summary>
public sealed class CliEnvironmentService(string userProfile, Func<string, string?>? getEnvironment = null)
{
    private static readonly string[] ExecutableExtensions = [".exe", ".cmd", ".bat"];

    private readonly string _profile = userProfile ?? throw new ArgumentNullException(nameof(userProfile));
    private readonly Func<string, string?> _env = getEnvironment ?? Environment.GetEnvironmentVariable;

    public string? FindClaude() => FindExecutable("claude",
    [
        Path.Combine(_profile, ".local", "bin", "claude.exe"),
        Path.Combine(_env("APPDATA") ?? Path.Combine(_profile, "AppData", "Roaming"), "npm", "claude.cmd"),
    ]);

    public string? FindAgy() => FindExecutable("agy",
    [
        Path.Combine(_env("LOCALAPPDATA") ?? Path.Combine(_profile, "AppData", "Local"), "Programs", "Antigravity", "bin", "agy.cmd"),
        Path.Combine(_env("LOCALAPPDATA") ?? Path.Combine(_profile, "AppData", "Local"), "Programs", "Antigravity", "bin", "agy.exe"),
    ]);

    /// <summary>Claude Code 在 Windows 上用 Git Bash 跑 hooks 与 Bash 工具。</summary>
    public string? FindGitBash()
    {
        var candidates = new List<string?>
        {
            _env("CLAUDE_CODE_GIT_BASH_PATH"),
            _env("ProgramFiles") is { } pf ? Path.Combine(pf, "Git", "bin", "bash.exe") : null,
            _env("ProgramFiles(x86)") is { } pf86 ? Path.Combine(pf86, "Git", "bin", "bash.exe") : null,
            _env("LOCALAPPDATA") is { } la ? Path.Combine(la, "Programs", "Git", "bin", "bash.exe") : null,
        };
        if (FindOnPath("git") is { } git)
        {
            // ...\Git\cmd\git.exe 或 ...\Git\bin\git.exe → ...\Git\bin\bash.exe
            var gitRoot = Path.GetDirectoryName(Path.GetDirectoryName(git));
            if (gitRoot is not null)
            {
                candidates.Add(Path.Combine(gitRoot, "bin", "bash.exe"));
            }
        }
        return candidates.FirstOrDefault(c => !string.IsNullOrWhiteSpace(c) && File.Exists(c));
    }

    /// <summary>先找固定位置，再按 PATH 找（.exe 优先于 .cmd）。</summary>
    public string? FindExecutable(string name, IEnumerable<string> knownLocations)
    {
        ArgumentNullException.ThrowIfNull(knownLocations);
        return knownLocations.FirstOrDefault(File.Exists) ?? FindOnPath(name);
    }

    public string? FindOnPath(string name)
    {
        var path = _env("PATH") ?? "";
        foreach (var ext in ExecutableExtensions)
        {
            foreach (var dir in path.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
            {
                try
                {
                    var candidate = Path.Combine(Environment.ExpandEnvironmentVariables(dir.Trim('"')), name + ext);
                    if (File.Exists(candidate))
                    {
                        return candidate;
                    }
                }
                catch (ArgumentException)
                {
                    // PATH 里有非法字符的项跳过。
                }
            }
        }
        return null;
    }

    public static async Task<string?> GetVersionAsync(string executable, CancellationToken cancellationToken = default)
    {
        try
        {
            var result = await ProcessRunner.RunAsync(executable, ["--version"], TimeSpan.FromSeconds(20), cancellationToken: cancellationToken).ConfigureAwait(false);
            return result.TimedOut ? null : FirstLine(result.Output);
        }
        catch (System.ComponentModel.Win32Exception)
        {
            return null;
        }
    }

    public static async Task<ClaudeAuthInfo?> GetClaudeAuthAsync(string claudePath, CancellationToken cancellationToken = default)
    {
        try
        {
            var result = await ProcessRunner.RunAsync(claudePath, ["auth", "status"], TimeSpan.FromSeconds(30), cancellationToken: cancellationToken).ConfigureAwait(false);
            return result.TimedOut ? null : ParseAuthStatus(result.Output);
        }
        catch (System.ComponentModel.Win32Exception)
        {
            return null;
        }
    }

    /// <summary>从 <c>claude auth status</c> 输出里取第一个 JSON 对象的 loggedIn / authMethod。</summary>
    public static ClaudeAuthInfo? ParseAuthStatus(string output)
    {
        var start = output?.IndexOf('{', StringComparison.Ordinal) ?? -1;
        var end = output?.LastIndexOf('}') ?? -1;
        if (start < 0 || end <= start)
        {
            return null;
        }
        try
        {
            using var doc = JsonDocument.Parse(output![start..(end + 1)]);
            var root = doc.RootElement;
            var loggedIn = root.TryGetProperty("loggedIn", out var v) && v.ValueKind == JsonValueKind.True;
            return new ClaudeAuthInfo(loggedIn, HookParser.Str(root, "authMethod"), HookParser.Str(root, "email"), HookParser.Str(root, "subscriptionType"));
        }
        catch (JsonException)
        {
            return null;
        }
    }

    public async Task<CliEnvironmentReport> CheckAsync(CancellationToken cancellationToken = default)
    {
        var claude = FindClaude();
        var agy = FindAgy();
        var claudeVersion = claude is null ? Task.FromResult<string?>(null) : GetVersionAsync(claude, cancellationToken);
        var agyVersion = agy is null ? Task.FromResult<string?>(null) : GetVersionAsync(agy, cancellationToken);
        var auth = claude is null ? Task.FromResult<ClaudeAuthInfo?>(null) : GetClaudeAuthAsync(claude, cancellationToken);
        await Task.WhenAll(claudeVersion, agyVersion, auth).ConfigureAwait(false);

        return new CliEnvironmentReport(
            new CliToolInfo(SessionTool.Claude, claude, await claudeVersion.ConfigureAwait(false)),
            new CliToolInfo(SessionTool.Agy, agy, await agyVersion.ConfigureAwait(false)),
            FindGitBash(),
            await auth.ConfigureAwait(false),
            HookInstaller.Status(SessionTool.Claude, HookInstaller.ClaudeSettingsPath(_profile)),
            HookInstaller.Status(SessionTool.Agy, HookInstaller.AgyHooksPath(_profile)));
    }

    private static string? FirstLine(string text) =>
        text.Split('\n').Select(l => l.Trim()).FirstOrDefault(l => l.Length > 0);
}

/// <summary>官方安装方式（只走各家官方渠道）。</summary>
public static class ToolInstallCommands
{
    /// <summary>Claude Code 官方 Windows 原生安装脚本。</summary>
    public static readonly (string File, string[] Args, string Display) Claude =
        ("powershell.exe", ["-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", "irm https://claude.ai/install.ps1 | iex"],
         "irm https://claude.ai/install.ps1 | iex");

    /// <summary>Git for Windows（Claude Code 依赖其中的 Git Bash）。</summary>
    public static readonly (string File, string[] Args, string Display) Git =
        ("winget", ["install", "--id", "Git.Git", "-e", "--source", "winget", "--accept-package-agreements", "--accept-source-agreements"],
         "winget install --id Git.Git -e");

    /// <summary>agy 随 Google Antigravity 安装，Windows 安装命令未经本机核实，只引导去官方下载页。</summary>
    public const string AgyDownloadUrl = "https://antigravity.google/download";
}
