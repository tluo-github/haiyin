using System.Security.Cryptography;
using System.Text;
using Haiyin.Core.Accounts;
using Haiyin.Core.Hosting;
using Haiyin.Core.Models;
using Haiyin.Core.Storage;

namespace Haiyin.Core.Tests;

/// <summary>W24：agy 多账号（凭据搬运、切号、租约、崩溃恢复、全量查额度、托管启动）。</summary>
public class W24Tests
{
    private static readonly DateTimeOffset BaseTime = new(2026, 12, 25, 18, 0, 0, TimeSpan.FromHours(8));

    // ---------------- 内存替身与假时钟 ----------------

    private sealed class FakeCredentialStore : ICredentialStore
    {
        private readonly Dictionary<string, (string User, byte[] Blob)> _entries = new(StringComparer.Ordinal);

        public int WriteCount { get; private set; }
        public int DeleteCount { get; private set; }
        public Action<string>? OnBeforeWrite { get; set; }
        public Action<string>? OnBeforeDelete { get; set; }

        public byte[]? Read(string target) =>
            _entries.TryGetValue(target, out var entry) ? (byte[])entry.Blob.Clone() : null;

        public void Write(string target, string userName, byte[] blob)
        {
            OnBeforeWrite?.Invoke(target);
            WriteCount++;
            _entries[target] = (userName, (byte[])blob.Clone());
        }

        public void Delete(string target)
        {
            OnBeforeDelete?.Invoke(target);
            DeleteCount++;
            _entries.Remove(target);
        }

        public void ResetCounts()
        {
            WriteCount = 0;
            DeleteCount = 0;
        }

        public void PutRaw(string target, string userName, byte[] blob) =>
            _entries[target] = (userName, (byte[])blob.Clone());
    }

    private sealed class FakeClock(DateTimeOffset start) : TimeProvider
    {
        private readonly Lock _gate = new();
        private readonly List<FakeTimer> _timers = [];
        private DateTimeOffset _now = start;

        public override DateTimeOffset GetUtcNow()
        {
            lock (_gate)
            {
                return _now;
            }
        }

        public void Advance(TimeSpan delta)
        {
            List<FakeTimer> due = [];
            lock (_gate)
            {
                _now += delta;
                foreach (var t in _timers)
                {
                    if (t.DueAt is { } at && at <= _now)
                    {
                        due.Add(t);
                    }
                }
            }
            foreach (var t in due)
            {
                t.Fire();
            }
        }

        public override ITimer CreateTimer(TimerCallback callback, object? state, TimeSpan dueTime, TimeSpan period)
        {
            var timer = new FakeTimer(this, callback, state);
            timer.Change(dueTime, period);
            lock (_gate)
            {
                _timers.Add(timer);
            }
            return timer;
        }

        private sealed class FakeTimer(FakeClock clock, TimerCallback callback, object? state) : ITimer
        {
            public DateTimeOffset? DueAt { get; private set; }
            private TimeSpan _period = Timeout.InfiniteTimeSpan;
            private bool _disposed;

            public bool Change(TimeSpan dueTime, TimeSpan period)
            {
                lock (clock._gate)
                {
                    if (_disposed)
                    {
                        return false;
                    }
                    _period = period;
                    if (dueTime == Timeout.InfiniteTimeSpan)
                    {
                        DueAt = null;
                    }
                    else if (dueTime <= TimeSpan.Zero)
                    {
                        DueAt = null;
                        ThreadPool.QueueUserWorkItem(_ => callback(state));
                    }
                    else
                    {
                        DueAt = clock._now + dueTime;
                    }
                    return true;
                }
            }

            public void Fire()
            {
                lock (clock._gate)
                {
                    if (_disposed)
                    {
                        return;
                    }
                    DueAt = _period == Timeout.InfiniteTimeSpan || _period <= TimeSpan.Zero ? null : clock._now + _period;
                }
                callback(state);
            }

            public void Dispose()
            {
                lock (clock._gate)
                {
                    _disposed = true;
                    DueAt = null;
                    clock._timers.Remove(this);
                }
            }

            public ValueTask DisposeAsync()
            {
                Dispose();
                return ValueTask.CompletedTask;
            }
        }
    }

    private static byte[] PlainBlob(string refresh, string? expiry = null, string access = "acc-secret-1")
    {
        var exp = expiry is null ? "" : $",\"expiry\":\"{expiry}\"";
        return Encoding.UTF8.GetBytes($"{{\"token\":{{\"access_token\":\"{access}\",\"refresh_token\":\"{refresh}\"{exp}}}}}");
    }

    private static byte[] GoKeyringBlob(string refresh, string? expiry = null, string access = "acc-secret-2")
    {
        var json = PlainBlob(refresh, expiry, access);
        return Encoding.UTF8.GetBytes("go-keyring-base64:" + Convert.ToBase64String(json));
    }

    private static string ExpectedFingerprint(string refresh) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(refresh)))[..24].ToLowerInvariant();

    private static (AgyAccounts Accounts, FakeCredentialStore Store, FakeClock Clock, string ProfileDir, HaiyinPaths Paths) CreateEnv(TempDir dir, bool useDefaultLayout = false)
    {
        var profile = Directory.CreateDirectory(Path.Combine(dir.Path, "user")).FullName;
        var root = useDefaultLayout ? HaiyinPaths.ResolveRoot(null, profile) : Path.Combine(dir.Path, "custom-data");
        var paths = new HaiyinPaths(root);
        var store = new FakeCredentialStore();
        var clock = new FakeClock(BaseTime);
        return (new AgyAccounts(paths, profile, store, clock), store, clock, profile, paths);
    }

    // ---------------- 测试 ----------------

    [Fact]
    public void ParsesBothEncodingsComputesFingerprintAndPicksUnifiedFirst()
    {
        const string refresh = "1//super-secret-refresh-token";
        var plain = AgyToken.TryParse(PlainBlob(refresh, "2026-12-25T19:00:00Z"))!;
        var encoded = AgyToken.TryParse(GoKeyringBlob(refresh, "2026-12-25T19:00:00Z"))!;

        Assert.Equal(ExpectedFingerprint(refresh), plain.Fingerprint);
        Assert.Equal(plain.Fingerprint, encoded.Fingerprint);
        Assert.Equal(new DateTimeOffset(2026, 12, 25, 19, 0, 0, TimeSpan.Zero), plain.Expiry);
        Assert.Equal(plain.Expiry, encoded.Expiry);

        // unified.token / 顶层结构同样支持
        var nested = AgyToken.TryParse(Encoding.UTF8.GetBytes($"{{\"unified\":{{\"token\":{{\"refresh_token\":\"{refresh}\"}}}}}}"))!;
        Assert.Equal(plain.Fingerprint, nested.Fingerprint);
        Assert.Null(AgyToken.TryParse(Encoding.UTF8.GetBytes("go-keyring-base64:%%%not-base64%%%")));
        Assert.Null(AgyToken.TryParse(Encoding.UTF8.GetBytes("{}")));
        Assert.Null(AgyToken.TryParse([]));

        // 同时存在 unified 和 legacy 时以 unified 为准；unified 坏了退回 legacy
        var legacyBlob = PlainBlob("legacy-rt");
        var unifiedBlob = GoKeyringBlob("unified-rt");
        var picked = AgyAccounts.Pick(unifiedBlob, legacyBlob)!;
        Assert.Equal(AgyLoginKind.Unified, picked.Kind);
        Assert.Equal(ExpectedFingerprint("unified-rt"), picked.Token.Fingerprint);

        var fallback = AgyAccounts.Pick(Encoding.UTF8.GetBytes("corrupt"), legacyBlob)!;
        Assert.Equal(AgyLoginKind.Legacy, fallback.Kind);
        Assert.Equal(ExpectedFingerprint("legacy-rt"), fallback.Token.Fingerprint);
    }

    [Fact]
    public void AdoptDeduplicatesByFingerprintAndEmailAndNamespacesCustomDataDir()
    {
        using var dir = new TempDir();
        var (accounts, store, clock, _, _) = CreateEnv(dir, useDefaultLayout: false);

        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, GoKeyringBlob("rt-a", "2026-12-25T19:00:00Z"));
        var first = accounts.Adopt("A@Example.com")!;
        Assert.Equal("agy-1", first.Name);
        Assert.Equal("a@example.com", first.Email);
        Assert.Equal(AgyLoginKind.Unified, first.Kind);
        // 自定义数据目录的目标名必须带短哈希，避免污染正式凭据
        Assert.StartsWith("haiyin.agy.", accounts.VaultTarget("agy-1"), StringComparison.Ordinal);
        Assert.EndsWith(":agy-1", accounts.VaultTarget("agy-1"), StringComparison.Ordinal);

        // 默认数据目录的目标名就是 haiyin.agy:<名字>
        using var defaultDir = new TempDir();
        var (defaultAccounts, _, _, _, _) = CreateEnv(defaultDir, useDefaultLayout: true);
        Assert.Equal("haiyin.agy:agy-1", defaultAccounts.VaultTarget("agy-1"));

        // 同一指纹再收录：更新原条目而不是新建 agy-2
        clock.Advance(TimeSpan.FromMinutes(5));
        var updatedSameFp = accounts.Adopt("a@example.com")!;
        Assert.Equal("agy-1", updatedSameFp.Name);
        Assert.Equal(first.SavedAt, updatedSameFp.SavedAt);
        Assert.True(updatedSameFp.UpdatedAt > first.UpdatedAt);
        Assert.Single(accounts.List());

        // 同一邮箱换了新 refresh_token（重登）：同样更新原条目
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, GoKeyringBlob("rt-a-new", "2026-12-25T20:00:00Z"));
        var updatedSameEmail = accounts.Adopt("a@example.com")!;
        Assert.Equal("agy-1", updatedSameEmail.Name);
        Assert.Equal(ExpectedFingerprint("rt-a-new"), updatedSameEmail.Fingerprint);
        Assert.Single(accounts.List());

        // 不同账号收录成 agy-2
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, GoKeyringBlob("rt-b", "2026-12-25T21:00:00Z"));
        var second = accounts.Adopt("b@example.com")!;
        Assert.Equal("agy-2", second.Name);
        Assert.Equal(2, accounts.List().Count);
    }

    [Fact]
    public void ActivateSwitchesEntriesAndSessionFlagAndSkipsWhenAlreadyActive()
    {
        using var dir = new TempDir();
        var (accounts, store, _, _, _) = CreateEnv(dir);

        // 账号 1：unified + 0 字节标记文件
        var blob1 = GoKeyringBlob("rt-1", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob1);
        Directory.CreateDirectory(Path.GetDirectoryName(accounts.LiveSessionFlagPath)!);
        File.WriteAllBytes(accounts.LiveSessionFlagPath, []);
        accounts.Adopt("a@example.com");

        // 账号 2：legacy，无标记文件
        store.Delete(AgyAccounts.UnifiedTarget);
        File.Delete(accounts.LiveSessionFlagPath);
        var blob2 = PlainBlob("rt-2", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.LegacyTarget, AgyAccounts.LegacyUser, blob2);
        accounts.Adopt("b@example.com");

        // 当前已是 agy-2：再次激活不得有任何写删操作
        store.ResetCounts();
        accounts.Activate("agy-2");
        Assert.Equal(0, store.WriteCount);
        Assert.Equal(0, store.DeleteCount);

        // 切到 agy-1：写 unified、删 legacy、恢复 0 字节标记文件
        accounts.Activate("agy-1");
        Assert.Equal(blob1, store.Read(AgyAccounts.UnifiedTarget));
        Assert.Null(store.Read(AgyAccounts.LegacyTarget));
        Assert.True(File.Exists(accounts.LiveSessionFlagPath));
        Assert.Empty(File.ReadAllBytes(accounts.LiveSessionFlagPath));

        // 再次激活 agy-1：跳过覆写
        store.ResetCounts();
        accounts.Activate("agy-1");
        Assert.Equal(0, store.WriteCount);
        Assert.Equal(0, store.DeleteCount);

        // 切回 agy-2：写 legacy、删 unified、删标记文件
        accounts.Activate("agy-2");
        Assert.Equal(blob2, store.Read(AgyAccounts.LegacyTarget));
        Assert.Null(store.Read(AgyAccounts.UnifiedTarget));
        Assert.False(File.Exists(accounts.LiveSessionFlagPath));
    }

    [Fact]
    public void ActivateWithCorruptOrMissingVaultLeavesCurrentLoginUntouched()
    {
        using var dir = new TempDir();
        var (accounts, store, _, _, _) = CreateEnv(dir);

        var blob1 = GoKeyringBlob("rt-1-secret-value", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob1);
        Directory.CreateDirectory(Path.GetDirectoryName(accounts.LiveSessionFlagPath)!);
        File.WriteAllBytes(accounts.LiveSessionFlagPath, [1, 2, 3]);
        accounts.Adopt("a@example.com");

        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, GoKeyringBlob("rt-2-secret-value", "2026-12-25T19:00:00Z"));
        accounts.Adopt("b@example.com");

        // 回到 agy-1 作为当前登录
        accounts.Activate("agy-1");

        // 破坏 agy-2 副本
        store.PutRaw(accounts.VaultTarget("agy-2"), "agy-2", Encoding.UTF8.GetBytes("broken-secret-payload"));
        var exCorrupt = Assert.Throws<InvalidOperationException>(() => accounts.Activate("agy-2"));
        Assert.Contains("重新登录", exCorrupt.Message, StringComparison.Ordinal);
        Assert.DoesNotContain("broken-secret-payload", exCorrupt.Message, StringComparison.Ordinal);
        Assert.Equal(blob1, store.Read(AgyAccounts.UnifiedTarget));
        Assert.Equal([1, 2, 3], File.ReadAllBytes(accounts.LiveSessionFlagPath));

        // 删除 agy-2 副本
        store.Delete(accounts.VaultTarget("agy-2"));
        var exMissing = Assert.Throws<InvalidOperationException>(() => accounts.Activate("agy-2"));
        Assert.Contains("重新登录", exMissing.Message, StringComparison.Ordinal);
        Assert.Equal(blob1, store.Read(AgyAccounts.UnifiedTarget));
        Assert.Equal([1, 2, 3], File.ReadAllBytes(accounts.LiveSessionFlagPath));
    }

    [Fact]
    public void ActivateRollsBackWhenMidwayWriteFails()
    {
        using var dir = new TempDir();
        var (accounts, store, _, _, _) = CreateEnv(dir);

        var blob1 = GoKeyringBlob("rt-1", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob1);
        Directory.CreateDirectory(Path.GetDirectoryName(accounts.LiveSessionFlagPath)!);
        File.WriteAllBytes(accounts.LiveSessionFlagPath, [9, 8]);
        accounts.Adopt("a@example.com");

        var blob2 = PlainBlob("rt-2", "2026-12-25T19:00:00Z");
        store.Delete(AgyAccounts.UnifiedTarget);
        File.Delete(accounts.LiveSessionFlagPath);
        store.PutRaw(AgyAccounts.LegacyTarget, AgyAccounts.LegacyUser, blob2);
        accounts.Adopt("b@example.com");

        accounts.Activate("agy-1");

        // 模拟写入 legacy 成功，但在删 unified 时抛错 -> 必须回滚到 agy-1
        var failOnce = true;
        store.OnBeforeDelete = target =>
        {
            if (failOnce && target == AgyAccounts.UnifiedTarget)
            {
                failOnce = false;
                throw new IOException("模拟中途失败");
            }
        };

        Assert.Throws<IOException>(() => accounts.Activate("agy-2"));
        Assert.Equal(blob1, store.Read(AgyAccounts.UnifiedTarget));
        Assert.Null(store.Read(AgyAccounts.LegacyTarget));
        Assert.Equal([9, 8], File.ReadAllBytes(accounts.LiveSessionFlagPath));
    }

    [Fact]
    public void SyncCurrentOnlyOverwritesWithNewerExpiry()
    {
        using var dir = new TempDir();
        var (accounts, store, _, _, _) = CreateEnv(dir);

        var v1 = GoKeyringBlob("rt-1", "2026-12-25T19:00:00Z", "acc-v1");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, v1);
        accounts.Adopt("a@example.com");

        // 更旧的 expiry 不覆盖
        var older = GoKeyringBlob("rt-1", "2026-12-25T18:00:00Z", "acc-old");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, older);
        Assert.Null(accounts.SyncCurrent());
        Assert.Equal(v1, store.Read(accounts.VaultTarget("agy-1")));

        // 相同 expiry 不覆盖
        var same = GoKeyringBlob("rt-1", "2026-12-25T19:00:00Z", "acc-same");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, same);
        Assert.Null(accounts.SyncCurrent());
        Assert.Equal(v1, store.Read(accounts.VaultTarget("agy-1")));

        // 更新的 expiry 写回副本
        var newer = GoKeyringBlob("rt-1", "2026-12-25T21:00:00Z", "acc-new");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, newer);
        Assert.Equal("agy-1", accounts.SyncCurrent());
        Assert.Equal(newer, store.Read(accounts.VaultTarget("agy-1")));
    }

    [Fact]
    public void RemoveNonCurrentKeepsLiveAndRemoveCurrentClearsLive()
    {
        using var dir = new TempDir();
        var (accounts, store, _, _, _) = CreateEnv(dir);

        var blob1 = GoKeyringBlob("rt-1", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob1);
        Directory.CreateDirectory(Path.GetDirectoryName(accounts.LiveSessionFlagPath)!);
        File.WriteAllBytes(accounts.LiveSessionFlagPath, []);
        accounts.Adopt("a@example.com");

        var blob2 = GoKeyringBlob("rt-2", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob2);
        accounts.Adopt("b@example.com");

        // 当前是 agy-2；删非当前 agy-1 不影响本机登录
        accounts.Remove("agy-1");
        Assert.Null(store.Read(accounts.VaultTarget("agy-1")));
        Assert.False(File.Exists(accounts.SessionFlagCopyPath("agy-1")));
        Assert.Equal(blob2, store.Read(AgyAccounts.UnifiedTarget));
        Assert.Single(accounts.List());

        // 删当前 agy-2：副本、清单、本机条目与标记全部清除
        accounts.Remove("agy-2");
        Assert.Null(store.Read(accounts.VaultTarget("agy-2")));
        Assert.Null(store.Read(AgyAccounts.UnifiedTarget));
        Assert.False(File.Exists(accounts.LiveSessionFlagPath));
        Assert.Empty(accounts.List());
    }

    [Fact]
    public async Task ProbeAllRestoresOriginalOnSuccessFailureAndCancellationAndSkipsSwitchForSingleAccount()
    {
        using var dir = new TempDir();
        var (accounts, store, _, _, _) = CreateEnv(dir);

        var blob1 = GoKeyringBlob("rt-1", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob1);

        // 1. 首次刷新自动收录，且只有一个账号时不切换
        var seen = new List<string?>();
        store.ResetCounts();
        var single = await AccountProbe.AgyAllAsync(accounts, _ => Task.FromResult(
            new AccountState(null, true, "a@example.com", null, [new QuotaWindow("Gemini", "5 小时", 20, null, null)], null)),
            s => seen.Add(s.Name));
        Assert.Single(single);
        Assert.Equal("agy-1", single[0].Name);
        Assert.Equal(["agy-1"], seen);
        // 再次刷新单个已收录账号：0 次凭据写删
        store.ResetCounts();
        await AccountProbe.AgyAllAsync(accounts, _ => Task.FromResult(
            new AccountState(null, true, "a@example.com", null, [], null)));
        Assert.Equal(0, store.WriteCount);
        Assert.Equal(0, store.DeleteCount);

        // 2. 添加第二个账号并切回 agy-1
        var blob2 = GoKeyringBlob("rt-2", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob2);
        accounts.Adopt("b@example.com");
        accounts.Activate("agy-1");

        // 全部探测：agy-2 查询时顺便模拟 agy 刷新了 token，最终应回到 agy-1 且 agy-2 副本更新
        var blob2Refreshed = GoKeyringBlob("rt-2", "2026-12-25T22:00:00Z", "acc-refreshed");
        var callbacks = new List<string?>();
        var all = await AccountProbe.AgyAllAsync(accounts, _ =>
        {
            var cur = accounts.CurrentProfileName();
            if (cur == "agy-2")
            {
                store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob2Refreshed);
            }
            return Task.FromResult(new AccountState(null, true, cur == "agy-1" ? "a@example.com" : "b@example.com", null, [], null));
        }, s => callbacks.Add(s.Name));
        Assert.Equal(["agy-1", "agy-2"], all.Select(x => x.Name));
        Assert.Equal(2, callbacks.Count);
        Assert.Equal("agy-1", accounts.CurrentProfileName());
        Assert.Equal(blob1, store.Read(AgyAccounts.UnifiedTarget));
        Assert.Equal(blob2Refreshed, store.Read(accounts.VaultTarget("agy-2")));
        Assert.False(File.Exists(accounts.PendingPath));

        // 3. 某个账号探测抛异常 -> 依然回到原账号并清掉 pending.json
        await Assert.ThrowsAsync<InvalidOperationException>(() => AccountProbe.AgyAllAsync(accounts, _ =>
        {
            if (accounts.CurrentProfileName() == "agy-2")
            {
                throw new InvalidOperationException("模拟探测失败");
            }
            return Task.FromResult(new AccountState(null, true, "a@example.com", null, [], null));
        }));
        Assert.Equal("agy-1", accounts.CurrentProfileName());
        Assert.False(File.Exists(accounts.PendingPath));

        // 4. 探测中途取消 -> 依然回到原账号并清掉 pending.json
        using var cts = new CancellationTokenSource();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => AccountProbe.AgyAllAsync(accounts, ct =>
        {
            if (accounts.CurrentProfileName() == "agy-2")
            {
                cts.Cancel();
                ct.ThrowIfCancellationRequested();
            }
            return Task.FromResult(new AccountState(null, true, "a@example.com", null, [], null));
        }, ct: cts.Token));
        Assert.Equal("agy-1", accounts.CurrentProfileName());
        Assert.False(File.Exists(accounts.PendingPath));
    }

    [Fact]
    public async Task PendingRestoreRecoversOriginalAccountOnStartup()
    {
        using var dir = new TempDir();
        var (accounts, store, _, _, _) = CreateEnv(dir);

        var blob1 = GoKeyringBlob("rt-1", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob1);
        accounts.Adopt("a@example.com");

        var blob2 = GoKeyringBlob("rt-2", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob2);
        accounts.Adopt("b@example.com");

        // 模拟切到 agy-2 后崩溃，pending.json 里记录应恢复到 agy-1
        accounts.SetPendingRestore("agy-1");
        Assert.Equal("agy-2", accounts.CurrentProfileName());

        var recovered = await accounts.RecoverPendingAsync();
        Assert.Equal("agy-1", recovered);
        Assert.Equal("agy-1", accounts.CurrentProfileName());
        Assert.False(File.Exists(accounts.PendingPath));
    }

    [Fact]
    public async Task LockMutualExclusionAndLeaseUseFakeClock()
    {
        using var dir = new TempDir();
        var (accounts, _, clock, _, _) = CreateEnv(dir);

        // 1. 文件锁互斥 + 超时
        using (var first = await accounts.AcquireLockAsync(forOwner: "agy-1"))
        {
            var blocked = accounts.AcquireLockAsync(forOwner: "agy-1", timeout: TimeSpan.FromMilliseconds(200));
            Assert.False(blocked.IsCompleted);
            clock.Advance(TimeSpan.FromMilliseconds(250));
            await Assert.ThrowsAsync<InvalidOperationException>(() => blocked);
        }

        // 2. 6 秒租约：同账号不互等，不同账号与排他操作必须等租约过期
        accounts.SetLease(owner: "agy-1");
        using (await accounts.AcquireLockAsync(forOwner: "agy-1", timeout: TimeSpan.FromMilliseconds(50)))
        {
            // 立刻拿到，无需推进时钟
        }

        var otherWait = accounts.AcquireLockAsync(forOwner: "agy-2", timeout: TimeSpan.FromSeconds(10));
        clock.Advance(TimeSpan.FromSeconds(5));
        await Task.Delay(20);
        Assert.False(otherWait.IsCompleted);

        clock.Advance(TimeSpan.FromSeconds(2));
        using (await otherWait)
        {
        }

        // 排他操作（forOwner == null）同样必须等租约到期
        accounts.SetLease(owner: "agy-2");
        var exclusiveWait = accounts.AcquireLockAsync(forOwner: null, timeout: TimeSpan.FromSeconds(10));
        clock.Advance(TimeSpan.FromSeconds(5));
        await Task.Delay(20);
        Assert.False(exclusiveWait.IsCompleted);

        clock.Advance(TimeSpan.FromSeconds(2));
        using (await exclusiveWait)
        {
        }
    }

    [Fact]
    public void SerializedFilesToStringsAndExceptionsNeverContainTokenSecrets()
    {
        using var dir = new TempDir();
        var (accounts, store, _, _, _) = CreateEnv(dir);
        const string refreshSecret = "rt-do-not-leak-987654321";
        const string accessSecret = "access-do-not-leak-123456789";

        var blob = GoKeyringBlob(refreshSecret, "2026-12-25T19:00:00Z", accessSecret);
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob);
        accounts.Adopt("a@example.com");
        accounts.SetPendingRestore("agy-1");

        var login = accounts.CurrentLogin()!;
        var snap = accounts.Snapshot();
        var profilesJson = File.ReadAllText(accounts.ProfilesPath);
        var pendingJson = File.ReadAllText(accounts.PendingPath);
        var combined = string.Join("\n", profilesJson, pendingJson, login.ToString(), login.Token.ToString(), snap.ToString());

        Assert.DoesNotContain(refreshSecret, combined, StringComparison.Ordinal);
        Assert.DoesNotContain(accessSecret, combined, StringComparison.Ordinal);
        Assert.DoesNotContain("go-keyring-base64:", combined, StringComparison.Ordinal);

        // 破坏副本后的异常信息也不能包含原始内容
        store.PutRaw(accounts.VaultTarget("agy-1"), "agy-1", Encoding.UTF8.GetBytes("bad-" + refreshSecret));
        var ex = Assert.Throws<InvalidOperationException>(() => accounts.Activate("agy-1"));
        Assert.DoesNotContain(refreshSecret, ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void LaunchPlanAndHostedSessionSupportAgyAccountAndNoServer()
    {
        Assert.DoesNotContain("--no-server", LaunchPlanner.Agy("agy.exe", "p", null).Arguments);
        Assert.Equal(["--dangerously-skip-permissions", "--no-server", "--conversation", "c-1"],
            LaunchPlanner.Agy("agy.exe", "p", "c-1", noServer: true).Arguments);

        using var t = new TestDb();
        using var dir = new TempDir();
        var profile = Directory.CreateDirectory(Path.Combine(dir.Path, "profile")).FullName;
        var workspace = Directory.CreateDirectory(Path.Combine(dir.Path, "work")).FullName;
        var store = new FakeCredentialStore();
        var clock = new FakeClock(BaseTime);
        var agyAccounts = new AgyAccounts(t.Paths, profile, store, clock);

        var blob1 = GoKeyringBlob("rt-1", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob1);
        agyAccounts.Adopt("a@example.com");
        var blob2 = GoKeyringBlob("rt-2", "2026-12-25T19:00:00Z");
        store.PutRaw(AgyAccounts.UnifiedTarget, AgyAccounts.UnifiedUser, blob2);
        agyAccounts.Adopt("b@example.com");
        agyAccounts.Activate("agy-1");

        // 用假 agy.cmd 验证参数含 --no-server，且启动前已切到 agy-2、启动后写了 agy-2 租约
        var argLog = Path.Combine(dir.Path, "args.txt");
        var fakeAgy = Path.Combine(dir.Path, "fake-agy.cmd");
        File.WriteAllText(fakeAgy, $"@echo off\r\necho %* > \"{argLog}\"\r\n");

        var sessions = new SessionStore(t.Db);
        using var manager = new HostedSessionManager(t.Paths, sessions, new WorkspaceStore(t.Db),
            () => new HostingEnvironment(profile, null, fakeAgy, null), clock, agyAccounts);

        var session = manager.StartNew(SessionTool.Agy, workspace, null, account: "agy-2");
        Assert.Equal("agy-2", session.Account);
        Assert.Equal("agy-2", agyAccounts.CurrentProfileName());
        var lease = agyAccounts.ReadLease();
        Assert.Equal("agy-2", lease.Owner);
        Assert.Equal(BaseTime + AgyAccounts.LaunchLease, lease.Until);

        // 先等假 agy 写完参数文件再结束进程，否则 ChangeAccount 会立刻停掉它
        var deadline = DateTime.UtcNow.AddSeconds(10);
        while ((!File.Exists(argLog) || new FileInfo(argLog).Length == 0) && DateTime.UtcNow < deadline)
        {
            Thread.Sleep(50);
        }
        Assert.True(File.Exists(argLog));
        Assert.Contains("--no-server", File.ReadAllText(argLog), StringComparison.Ordinal);

        // 换账号对 agy 同样生效
        manager.ChangeAccount(session.Id, "agy-1");
        Assert.Equal("agy-1", sessions.Get(session.Id)!.Account);
    }

    [Fact]
    public void WindowsCredentialStoreRoundTrip()
    {
        var store = new WindowsCredentialStore();
        var target = $"haiyin.test:{Guid.NewGuid():N}";
        var first = Encoding.UTF8.GetBytes("{\"ok\":true,\"n\":1}\0\u0001");
        var second = Encoding.UTF8.GetBytes("go-keyring-base64:eyJ2IjoyfQ==");
        try
        {
            Assert.Null(store.Read(target));
            store.Write(target, "haiyin-test", first);
            Assert.Equal(first, store.Read(target));

            store.Write(target, "haiyin-test", second);
            Assert.Equal(second, store.Read(target));

            store.Delete(target);
            Assert.Null(store.Read(target));
            // 重复删除应静默忽略
            store.Delete(target);
        }
        finally
        {
            store.Delete(target);
        }
    }
}
