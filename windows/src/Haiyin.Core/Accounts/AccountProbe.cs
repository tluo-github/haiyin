using System.ComponentModel;
using Haiyin.Core.Setup;

namespace Haiyin.Core.Accounts;

/// <summary>一个账号的登录信息与额度。</summary>
/// <param name="Name">Claude 副账号名；主账号与 agy 为 null。</param>
public sealed record AccountState(string? Name, bool LoggedIn, string? Email, string? Plan, IReadOnlyList<QuotaWindow> Quota, string? Error);

/// <summary>用官方命令查登录与额度；全部在后台隐藏运行。</summary>
public static class AccountProbe
{
    /// <summary>查额度不是会话，别触发状态 hooks。</summary>
    private const string NoHooks = """{"disableAllHooks":true}""";

    public static async Task<AccountState> ClaudeAsync(string claude, ClaudeAccounts accounts, string? name, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(accounts);
        try
        {
            var env = accounts.EnvironmentFor(name);
            var status = await ProcessRunner.RunAsync(claude, ["auth", "status"], TimeSpan.FromSeconds(30), environment: env, cancellationToken: ct).ConfigureAwait(false);
            var auth = status.TimedOut ? null : CliEnvironmentService.ParseAuthStatus(status.Output);
            if (auth is null)
            {
                return new AccountState(name, false, null, null, [], "没能读到登录状态，稍后再刷新。");
            }
            if (!auth.LoggedIn)
            {
                return new AccountState(name, false, null, null, [], null);
            }
            var usage = await ProcessRunner.RunAsync(claude, ["-p", "--no-session-persistence", "--output-format", "json", "--settings", NoHooks, "/usage"],
                TimeSpan.FromSeconds(60), environment: env, cancellationToken: ct).ConfigureAwait(false);
            var quota = usage.TimedOut ? [] : QuotaParser.Claude(QuotaParser.ClaudeResultText(usage.Output), DateTimeOffset.Now);
            return new AccountState(name, true, auth.Email, auth.Plan, quota,
                quota.Count > 0 ? null : usage.TimedOut ? "查额度超时，稍后再刷新。" : "这个账号没有返回订阅额度。");
        }
        catch (Win32Exception ex)
        {
            return new AccountState(name, false, null, null, [], "没能运行 Claude Code：" + ex.Message);
        }
    }

    public static async Task<AccountState> AgyAsync(string agy, CancellationToken ct = default)
    {
        var log = Path.Combine(Path.GetTempPath(), $"haiyin-agy-usage-{Guid.NewGuid():N}.log");
        try
        {
            var usage = await ProcessRunner.RunAsync(agy, ["--log-file", log, "usage", "--json"], TimeSpan.FromSeconds(45), cancellationToken: ct).ConfigureAwait(false);
            var quota = usage.TimedOut ? [] : QuotaParser.Agy(usage.Output);
            var email = File.Exists(log) ? QuotaParser.AgyEmail(await ReadSharedAsync(log, ct).ConfigureAwait(false)) : null;
            return new AccountState(null, quota.Count > 0 || email is not null, email, null, quota,
                quota.Count > 0 ? null : usage.TimedOut ? "查额度超时，稍后再刷新。" : "没查到额度，可能还没登录。");
        }
        catch (Win32Exception ex)
        {
            return new AccountState(null, false, null, null, [], "没能运行 agy：" + ex.Message);
        }
        finally
        {
            try
            {
                File.Delete(log);
            }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                // agy 的后台服务可能还占着，留在临时目录里
            }
        }
    }

    private static async Task<string> ReadSharedAsync(string path, CancellationToken ct)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var reader = new StreamReader(stream);
        return await reader.ReadToEndAsync(ct).ConfigureAwait(false);
    }
}
