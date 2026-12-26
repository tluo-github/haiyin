using System.ComponentModel;
using Haiyin.Core.Setup;

namespace Haiyin.Core.Accounts;

/// <summary>一个账号的登录信息与额度。</summary>
/// <param name="Name">Claude 副账号名或 agy 账号名；Claude 主账号为 null。</param>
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

    /// <summary>
    /// 查全部 agy 账号的额度：持锁，先收录 / 同步当前登录，再依次激活、查询、同步，最后放回原账号；
    /// 只有一个账号且已是当前登录时不切换。每查完一个回调一次。
    /// </summary>
    public static Task<IReadOnlyList<AccountState>> AgyAllAsync(string agy, AgyAccounts accounts, Action<AccountState>? onEach = null, CancellationToken ct = default) =>
        AgyAllAsync(accounts, token => AgyAsync(agy, token), onEach, ct);

    /// <summary>可注入探测函数的版本，便于单测离线验证切号、同步、异常与取消时的恢复。</summary>
    public static async Task<IReadOnlyList<AccountState>> AgyAllAsync(
        AgyAccounts accounts,
        Func<CancellationToken, Task<AccountState>> probeCurrent,
        Action<AccountState>? onEach = null,
        CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(accounts);
        ArgumentNullException.ThrowIfNull(probeCurrent);

        using var _ = await accounts.AcquireLockAsync(forOwner: null, ct: ct).ConfigureAwait(false);
        var results = new Dictionary<string, AccountState>(StringComparer.Ordinal);
        string? currentName = null;

        if (accounts.CurrentLogin() is { } current)
        {
            if (accounts.FindByFingerprint(current.Token.Fingerprint) is { } existing)
            {
                accounts.SyncCurrent();
                currentName = existing.Name;
            }
            else
            {
                // 首次刷新时自动收录当前登录
                var initial = await probeCurrent(ct).ConfigureAwait(false);
                var adopted = accounts.Adopt(initial.Email);
                if (adopted is not null)
                {
                    currentName = adopted.Name;
                    var named = initial with { Name = adopted.Name, Email = initial.Email ?? adopted.Email };
                    results[adopted.Name] = named;
                    onEach?.Invoke(named);
                }
            }
        }

        var profiles = accounts.List();
        if (profiles.Count == 0)
        {
            return [];
        }

        // 只有一个账号且正是当前登录：完全不切换、不写 pending
        if (profiles.Count == 1 && profiles[0].Name == currentName)
        {
            if (!results.TryGetValue(currentName, out var existing))
            {
                var state = await probeCurrent(ct).ConfigureAwait(false);
                accounts.SyncCurrent();
                accounts.UpdateEmail(currentName, state.Email);
                existing = state with { Name = currentName, Email = state.Email ?? profiles[0].Email };
                results[currentName] = existing;
                onEach?.Invoke(existing);
            }
            return [existing];
        }

        // 当前登录先查，免得多切一次，也把刷新过的 token 先带进快照
        if (currentName is not null && !results.ContainsKey(currentName))
        {
            var profile = profiles.First(p => p.Name == currentName);
            var state = await probeCurrent(ct).ConfigureAwait(false);
            accounts.SyncCurrent();
            accounts.UpdateEmail(currentName, state.Email);
            var named = state with { Name = currentName, Email = state.Email ?? profile.Email };
            results[currentName] = named;
            onEach?.Invoke(named);
        }

        var snapshot = accounts.Snapshot();
        if (currentName is not null)
        {
            accounts.SetPendingRestore(currentName);
        }
        try
        {
            foreach (var profile in profiles)
            {
                if (results.ContainsKey(profile.Name))
                {
                    continue;
                }
                ct.ThrowIfCancellationRequested();
                try
                {
                    accounts.Activate(profile.Name);
                }
                catch (InvalidOperationException ex)
                {
                    var failed = new AccountState(profile.Name, false, profile.Email, null, [], ex.Message);
                    results[profile.Name] = failed;
                    onEach?.Invoke(failed);
                    continue;
                }
                var state = await probeCurrent(ct).ConfigureAwait(false);
                accounts.SyncCurrent();
                accounts.UpdateEmail(profile.Name, state.Email);
                var named = state with { Name = profile.Name, Email = state.Email ?? profile.Email };
                results[profile.Name] = named;
                onEach?.Invoke(named);
            }
        }
        finally
        {
            accounts.Restore(snapshot);
            accounts.ClearPendingRestore();
        }

        var ordered = new List<AccountState>(profiles.Count);
        foreach (var profile in profiles)
        {
            if (results.TryGetValue(profile.Name, out var item))
            {
                ordered.Add(item);
            }
        }
        return ordered;
    }

    private static async Task<string> ReadSharedAsync(string path, CancellationToken ct)
    {
        using var stream = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete);
        using var reader = new StreamReader(stream);
        return await reader.ReadToEndAsync(ct).ConfigureAwait(false);
    }
}
