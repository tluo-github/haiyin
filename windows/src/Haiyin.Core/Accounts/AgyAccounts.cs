using System.Globalization;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Haiyin.Core.Accounts;

/// <summary>agy 登录在凭据管理器里的两种存法：新版 unified（带标记文件）与旧版 legacy。</summary>
[JsonConverter(typeof(JsonStringEnumConverter<AgyLoginKind>))]
public enum AgyLoginKind
{
    [JsonStringEnumMemberName("unified")]
    Unified,
    [JsonStringEnumMemberName("legacy")]
    Legacy,
}

/// <summary>
/// 已解析的 agy 凭据：只对外暴露指纹与过期时间，不暴露原始 token 内容，也不允许 ToString 带出任何凭据。
/// </summary>
public sealed class AgyToken
{
    private const string GoKeyringPrefix = "go-keyring-base64:";

    private readonly byte[] _raw;

    private AgyToken(byte[] raw, string fingerprint, DateTimeOffset? expiry)
    {
        _raw = raw;
        Fingerprint = fingerprint;
        Expiry = expiry;
    }

    /// <summary>refresh_token 的 SHA-256 前 24 位小写十六进制，用来跨刷新识别同一账号。</summary>
    public string Fingerprint { get; }

    /// <summary>token 的过期时间（缺失时为 null）。</summary>
    public DateTimeOffset? Expiry { get; }

    internal byte[] CopyRaw() => (byte[])_raw.Clone();

    internal bool RawEquals(AgyToken? other) => other is not null && _raw.AsSpan().SequenceEqual(other._raw);

    /// <summary>解析凭据原始字节（支持明文 JSON 与 go-keyring-base64: 两种编码）；读不懂返回 null。</summary>
    public static AgyToken? TryParse(byte[]? blob)
    {
        if (blob is null || blob.Length == 0)
        {
            return null;
        }
        var text = DecodeText(blob);
        if (string.IsNullOrEmpty(text))
        {
            return null;
        }
        byte[] jsonBytes;
        if (text.StartsWith(GoKeyringPrefix, StringComparison.Ordinal))
        {
            try
            {
                jsonBytes = Convert.FromBase64String(text[GoKeyringPrefix.Length..]);
            }
            catch (FormatException)
            {
                return null;
            }
        }
        else
        {
            jsonBytes = Encoding.UTF8.GetBytes(text);
        }

        try
        {
            using var doc = JsonDocument.Parse(jsonBytes);
            if (!TryExtractTokenObject(doc.RootElement, out var tokenObj, out var refresh))
            {
                return null;
            }
            DateTimeOffset? expiry = null;
            if (tokenObj.TryGetProperty("expiry", out var expEl) && expEl.ValueKind == JsonValueKind.String
                && DateTimeOffset.TryParse(expEl.GetString(), CultureInfo.InvariantCulture, DateTimeStyles.RoundtripKind, out var parsed))
            {
                expiry = parsed;
            }
            var fingerprint = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(refresh)))[..24].ToLowerInvariant();
            return new AgyToken((byte[])blob.Clone(), fingerprint, expiry);
        }
        catch (JsonException)
        {
            return null;
        }
    }

    private static string DecodeText(byte[] blob)
    {
        // go-keyring 默认按 UTF-8 存字节；兼容带 BOM 或 UTF-16LE 的情况，只用于读取解析，搬运仍用原始字节。
        var utf8 = Encoding.UTF8.GetString(blob).TrimStart('\uFEFF').Trim('\0', ' ', '\t', '\r', '\n');
        if (utf8.StartsWith('{') || utf8.StartsWith(GoKeyringPrefix, StringComparison.Ordinal))
        {
            return utf8;
        }
        if (blob.Length >= 2 && blob.Length % 2 == 0)
        {
            var utf16 = Encoding.Unicode.GetString(blob).TrimStart('\uFEFF').Trim('\0', ' ', '\t', '\r', '\n');
            if (utf16.StartsWith('{') || utf16.StartsWith(GoKeyringPrefix, StringComparison.Ordinal))
            {
                return utf16;
            }
        }
        return utf8;
    }

    /// <summary>兼容 token / unified.token / unified / 顶层四种结构（与 Mac 端一致）。</summary>
    private static bool TryExtractTokenObject(JsonElement root, out JsonElement tokenObj, out string refresh)
    {
        tokenObj = default;
        refresh = "";
        if (root.ValueKind != JsonValueKind.Object)
        {
            return false;
        }
        if (TryGetObject(root, "token", out var tok) && HasRefreshToken(tok, out refresh))
        {
            tokenObj = tok;
            return true;
        }
        if (TryGetObject(root, "unified", out var unified))
        {
            if (TryGetObject(unified, "token", out var utok) && HasRefreshToken(utok, out refresh))
            {
                tokenObj = utok;
                return true;
            }
            if (HasRefreshToken(unified, out refresh))
            {
                tokenObj = unified;
                return true;
            }
        }
        if (HasRefreshToken(root, out refresh))
        {
            tokenObj = root;
            return true;
        }
        return false;
    }

    private static bool TryGetObject(JsonElement parent, string name, out JsonElement obj)
    {
        obj = default;
        return parent.TryGetProperty(name, out obj) && obj.ValueKind == JsonValueKind.Object;
    }

    private static bool HasRefreshToken(JsonElement obj, out string refresh)
    {
        refresh = "";
        if (obj.TryGetProperty("refresh_token", out var r) && r.ValueKind == JsonValueKind.String)
        {
            var value = r.GetString();
            if (!string.IsNullOrEmpty(value))
            {
                refresh = value;
                return true;
            }
        }
        return false;
    }

    public override string ToString() => $"AgyToken({Fingerprint})";
}

/// <summary>当前本机凭据管理器里生效的 agy 登录。</summary>
public sealed class AgyLogin
{
    public AgyLogin(AgyLoginKind kind, AgyToken token)
    {
        Kind = kind;
        Token = token ?? throw new ArgumentNullException(nameof(token));
    }

    public AgyLoginKind Kind { get; }
    public AgyToken Token { get; }

    public override string ToString() => $"AgyLogin({Kind}, {Token.Fingerprint})";
}

/// <summary>保存在 <c>profiles.json</c> 里的 agy 账号元数据（绝不含凭据）。</summary>
public sealed record AgyProfile(
    string Name,
    string? Email,
    string Fingerprint,
    AgyLoginKind Kind,
    DateTimeOffset SavedAt,
    DateTimeOffset UpdatedAt);

/// <summary>内存里的本机 agy 登录快照（用于添加账号、轮流查额度时的完整恢复）。</summary>
public sealed class AgySnapshot
{
    internal AgySnapshot(byte[]? unifiedBlob, byte[]? legacyBlob, bool hasSessionFlag, byte[]? sessionFlagBytes)
    {
        UnifiedBlob = unifiedBlob is null ? null : (byte[])unifiedBlob.Clone();
        LegacyBlob = legacyBlob is null ? null : (byte[])legacyBlob.Clone();
        HasSessionFlag = hasSessionFlag;
        SessionFlagBytes = sessionFlagBytes is null ? null : (byte[])sessionFlagBytes.Clone();
    }

    internal byte[]? UnifiedBlob { get; }
    internal byte[]? LegacyBlob { get; }
    internal bool HasSessionFlag { get; }
    internal byte[]? SessionFlagBytes { get; }

    public override string ToString() => "AgySnapshot";
}

/// <summary>
/// agy 多账号管理：在本机 Windows 凭据管理器里整份保存与切换 agy 登录条目，
/// 并同步维护 <c>~/.gemini/antigravity-unified-session</c> 标记、跨进程锁、6 秒切号租约与崩溃恢复。
/// 凭据只存凭据管理器，绝不写入文件、数据库、日志或异常信息。
/// </summary>
public sealed class AgyAccounts
{
    public const string UnifiedTarget = "gemini:antigravity-unified";
    public const string UnifiedUser = "antigravity-unified";
    public const string LegacyTarget = "gemini:antigravity";
    public const string LegacyUser = "antigravity";
    public const string SessionFlagFileName = "antigravity-unified-session";

    /// <summary>启动 agy 后的保护租约（同 Mac 端 6 秒）：覆盖冷启动与读凭据，避免不同账号互相覆写。</summary>
    public static readonly TimeSpan LaunchLease = TimeSpan.FromSeconds(6);

    private static readonly TimeSpan DefaultLockTimeout = TimeSpan.FromSeconds(30);
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNamingPolicy = JsonNamingPolicy.CamelCase,
    };

    private readonly string _root;
    private readonly string _profilesFile;
    private readonly string _sessionsDir;
    private readonly string _lockFile;
    private readonly string _leaseFile;
    private readonly string _pendingFile;
    private readonly string _liveSessionFlag;
    private readonly string _vaultPrefix;
    private readonly ICredentialStore _store;
    private readonly TimeProvider _clock;

    public AgyAccounts(HaiyinPaths paths, string userProfile, ICredentialStore store, TimeProvider? clock = null)
    {
        ArgumentNullException.ThrowIfNull(paths);
        ArgumentException.ThrowIfNullOrWhiteSpace(userProfile);
        _store = store ?? throw new ArgumentNullException(nameof(store));
        _clock = clock ?? TimeProvider.System;

        _root = Path.Combine(paths.Root, "accounts", "agy");
        _profilesFile = Path.Combine(_root, "profiles.json");
        _sessionsDir = Path.Combine(_root, "sessions");
        _lockFile = Path.Combine(_root, "switch.lock");
        _leaseFile = Path.Combine(_root, "switch.lease");
        _pendingFile = Path.Combine(_root, "pending.json");
        _liveSessionFlag = Path.Combine(userProfile, ".gemini", SessionFlagFileName);

        // 自定义数据目录（HAIYIN_BASE_DIR）时目标名带短哈希，自测不污染正式账号
        var defaultRoot = HaiyinPaths.ResolveRoot(null, userProfile);
        var isDefault = string.Equals(paths.Root, defaultRoot, StringComparison.OrdinalIgnoreCase);
        _vaultPrefix = isDefault
            ? "haiyin.agy:"
            : $"haiyin.agy.{ShortHash(paths.Root)}:";
    }

    public static bool IsValidName(string? name) =>
        !string.IsNullOrEmpty(name) && name.Length <= 32 && name.All(c => c is >= 'a' and <= 'z' or >= '0' and <= '9' or '-' or '_');

    internal string ProfilesPath => _profilesFile;
    internal string PendingPath => _pendingFile;
    internal string LiveSessionFlagPath => _liveSessionFlag;
    internal string SessionFlagCopyPath(string name) =>
        IsValidName(name) ? Path.Combine(_sessionsDir, name) : throw new ArgumentException($"账号名不合法：{name}", nameof(name));

    internal string VaultTarget(string name) =>
        IsValidName(name) ? _vaultPrefix + name : throw new ArgumentException($"账号名不合法：{name}", nameof(name));

    public IReadOnlyList<AgyProfile> List() => LoadProfiles();

    public AgyProfile? Get(string name) =>
        IsValidName(name) ? LoadProfiles().FirstOrDefault(p => p.Name == name) : null;

    public bool Exists(string name) => Get(name) is not null;

    public AgyProfile? FindByFingerprint(string fingerprint) =>
        LoadProfiles().FirstOrDefault(p => string.Equals(p.Fingerprint, fingerprint, StringComparison.Ordinal));

    public AgyProfile? FindByEmail(string? email) =>
        string.IsNullOrWhiteSpace(email)
            ? null
            : LoadProfiles().FirstOrDefault(p => string.Equals(p.Email, email.Trim(), StringComparison.OrdinalIgnoreCase));

    /// <summary>读本机凭据管理器里当前生效的 agy 登录：两种条目都在时优先 unified。</summary>
    public AgyLogin? CurrentLogin() => Pick(_store.Read(UnifiedTarget), _store.Read(LegacyTarget));

    /// <summary>当前本机登录对应的已保存账号名（未登录或未收录为 null）。</summary>
    public string? CurrentProfileName() => CurrentLogin() is { } cur ? FindByFingerprint(cur.Token.Fingerprint)?.Name : null;

    public static AgyLogin? Pick(byte[]? unifiedBlob, byte[]? legacyBlob)
    {
        if (AgyToken.TryParse(unifiedBlob) is { } unified)
        {
            return new AgyLogin(AgyLoginKind.Unified, unified);
        }
        if (AgyToken.TryParse(legacyBlob) is { } legacy)
        {
            return new AgyLogin(AgyLoginKind.Legacy, legacy);
        }
        return null;
    }

    /// <summary>当前登录的指纹对得上某个已保存账号，且比副本更新（按 expiry）或登录种类变了，就写回副本。</summary>
    public string? SyncCurrent()
    {
        var current = CurrentLogin();
        if (current is null)
        {
            return null;
        }
        var profiles = LoadProfiles();
        var index = profiles.FindIndex(p => p.Fingerprint == current.Token.Fingerprint);
        if (index < 0)
        {
            return null;
        }
        var profile = profiles[index];
        if (current.Kind == AgyLoginKind.Unified && File.Exists(_liveSessionFlag))
        {
            SyncSessionFlagCopy(profile.Name, AgyLoginKind.Unified);
        }
        var saved = AgyToken.TryParse(_store.Read(VaultTarget(profile.Name)));
        if (saved is null)
        {
            return null;
        }
        var kindChanged = profile.Kind != current.Kind;
        if (!kindChanged && saved.RawEquals(current.Token))
        {
            return null;
        }
        if (!kindChanged && !IsNewer(current.Token.Expiry, saved.Expiry))
        {
            return null;
        }
        _store.Write(VaultTarget(profile.Name), profile.Name, current.Token.CopyRaw());
        SyncSessionFlagCopy(profile.Name, current.Kind);
        profiles[index] = profile with { Kind = current.Kind, UpdatedAt = _clock.GetUtcNow() };
        SaveProfiles(profiles);
        return profile.Name;
    }

    /// <summary>
    /// 把当前本机登录收录成已保存账号；指纹或邮箱已存在（或指定了 <paramref name="targetName"/>）就更新那一个。
    /// 本机没有有效登录返回 null。
    /// </summary>
    public AgyProfile? Adopt(string? email, string? targetName = null)
    {
        var current = CurrentLogin();
        if (current is null)
        {
            return null;
        }
        var normalizedEmail = string.IsNullOrWhiteSpace(email) ? null : email.Trim().ToLowerInvariant();
        var profiles = LoadProfiles();
        var existingIndex = -1;
        if (targetName is not null)
        {
            existingIndex = profiles.FindIndex(p => p.Name == targetName);
        }
        if (existingIndex < 0)
        {
            existingIndex = profiles.FindIndex(p => p.Fingerprint == current.Token.Fingerprint);
        }
        if (existingIndex < 0 && normalizedEmail is not null)
        {
            existingIndex = profiles.FindIndex(p => string.Equals(p.Email, normalizedEmail, StringComparison.OrdinalIgnoreCase));
        }

        var now = _clock.GetUtcNow();
        AgyProfile saved;
        if (existingIndex >= 0)
        {
            var old = profiles[existingIndex];
            saved = new AgyProfile(
                old.Name,
                normalizedEmail ?? old.Email,
                current.Token.Fingerprint,
                current.Kind,
                old.SavedAt,
                now);
            profiles[existingIndex] = saved;
        }
        else
        {
            var name = targetName is not null && IsValidName(targetName) ? targetName : NextName(profiles);
            saved = new AgyProfile(name, normalizedEmail, current.Token.Fingerprint, current.Kind, now, now);
            profiles.Add(saved);
        }

        _store.Write(VaultTarget(saved.Name), saved.Name, current.Token.CopyRaw());
        SyncSessionFlagCopy(saved.Name, saved.Kind);
        SaveProfiles(profiles);
        return saved;
    }

    /// <summary>仅更新账号的邮箱元数据（例如查额度时首次识别出邮箱）。</summary>
    public void UpdateEmail(string name, string? email)
    {
        if (string.IsNullOrWhiteSpace(email) || !IsValidName(name))
        {
            return;
        }
        var normalized = email.Trim().ToLowerInvariant();
        var profiles = LoadProfiles();
        var index = profiles.FindIndex(p => p.Name == name);
        if (index < 0 || string.Equals(profiles[index].Email, normalized, StringComparison.OrdinalIgnoreCase))
        {
            return;
        }
        profiles[index] = profiles[index] with { Email = normalized, UpdatedAt = _clock.GetUtcNow() };
        SaveProfiles(profiles);
    }

    /// <summary>
    /// 激活指定账号：先校验目标副本，再同步当前登录；若本机已是目标则不写任何内容；
    /// 否则写入目标条目、删另一种条目、同步标记文件。写到一半失败时把原登录放回。
    /// </summary>
    public void Activate(string name)
    {
        if (!IsValidName(name))
        {
            throw new InvalidOperationException("这个 agy 账号名无效，请在「账号与额度」里重新登录。");
        }
        var profile = Get(name)
            ?? throw new InvalidOperationException($"找不到 agy 账号「{name}」，请在「账号与额度」里重新登录。");
        var vaultToken = AgyToken.TryParse(_store.Read(VaultTarget(name)))
            ?? throw new InvalidOperationException($"agy 账号「{profile.Email ?? name}」的登录副本缺失或已损坏，请在「账号与额度」里重新登录。");

        // 目标副本确认完好后，再把当前登录同步回它自己的副本
        SyncCurrent();

        // 若目标正是当前登录，同步后可能更新了副本与登录种类
        profile = Get(name) ?? profile;
        vaultToken = AgyToken.TryParse(_store.Read(VaultTarget(name))) ?? vaultToken;

        if (IsAlreadyActive(profile, vaultToken))
        {
            return;
        }

        var backup = Snapshot();
        try
        {
            var (target, user, other) = profile.Kind == AgyLoginKind.Unified
                ? (UnifiedTarget, UnifiedUser, LegacyTarget)
                : (LegacyTarget, LegacyUser, UnifiedTarget);
            _store.Write(target, user, vaultToken.CopyRaw());
            _store.Delete(other);
            ApplySessionFlagFor(profile);
        }
        catch
        {
            TryRestore(backup);
            throw;
        }
    }

    /// <summary>先同步当前登录回对应副本，再只删除本机登录条目与标记文件（不调 agy logout）。</summary>
    public void Clear()
    {
        SyncCurrent();
        _store.Delete(UnifiedTarget);
        _store.Delete(LegacyTarget);
        DeleteFileIfExists(_liveSessionFlag);
    }

    /// <summary>在内存里保存当前本机登录条目与标记文件。</summary>
    public AgySnapshot Snapshot()
    {
        var hasFlag = File.Exists(_liveSessionFlag);
        var flagBytes = hasFlag ? File.ReadAllBytes(_liveSessionFlag) : null;
        return new AgySnapshot(_store.Read(UnifiedTarget), _store.Read(LegacyTarget), hasFlag, flagBytes);
    }

    /// <summary>把内存快照原样放回本机凭据管理器与标记文件。</summary>
    public void Restore(AgySnapshot snapshot)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        Exception? first = null;
        RunStep(() =>
        {
            if (snapshot.UnifiedBlob is not null)
            {
                _store.Write(UnifiedTarget, UnifiedUser, (byte[])snapshot.UnifiedBlob.Clone());
            }
            else
            {
                _store.Delete(UnifiedTarget);
            }
        });
        RunStep(() =>
        {
            if (snapshot.LegacyBlob is not null)
            {
                _store.Write(LegacyTarget, LegacyUser, (byte[])snapshot.LegacyBlob.Clone());
            }
            else
            {
                _store.Delete(LegacyTarget);
            }
        });
        RunStep(() =>
        {
            if (snapshot.HasSessionFlag)
            {
                WriteFileAtomic(_liveSessionFlag, snapshot.SessionFlagBytes ?? []);
            }
            else
            {
                DeleteFileIfExists(_liveSessionFlag);
            }
        });
        if (first is not null)
        {
            throw first;
        }

        void RunStep(Action step)
        {
            try
            {
                step();
            }
#pragma warning disable CA1031 // 恢复要尽量把三项都放回，先记住首个异常再继续
            catch (Exception ex)
#pragma warning restore CA1031
            {
                first ??= ex;
            }
        }
    }

    /// <summary>删除已保存账号：删副本、标记备份与清单；若正是当前登录，同时清掉本机登录。</summary>
    public void Remove(string name)
    {
        if (!IsValidName(name))
        {
            return;
        }
        var profiles = LoadProfiles();
        var profile = profiles.FirstOrDefault(p => p.Name == name);
        var isCurrent = profile is not null && CurrentLogin() is { } cur && cur.Token.Fingerprint == profile.Fingerprint;

        _store.Delete(VaultTarget(name));
        DeleteFileIfExists(SessionFlagCopyPath(name));
        if (profile is not null)
        {
            profiles.RemoveAll(p => p.Name == name);
            SaveProfiles(profiles);
        }
        if (isCurrent)
        {
            // 先从清单删掉再 Clear，避免 SyncCurrent 又把刚删的副本写回去
            Clear();
        }
    }

    // ---------------- 崩溃保护（pending.json） ----------------

    /// <summary>切走前记录「完成后应恢复到的账号名」（只写账号名，绝不写凭据）。</summary>
    public void SetPendingRestore(string accountName)
    {
        if (!IsValidName(accountName))
        {
            throw new ArgumentException($"账号名不合法：{accountName}", nameof(accountName));
        }
        var json = JsonSerializer.SerializeToUtf8Bytes(new PendingDocument(accountName), JsonOptions);
        WriteFileAtomic(_pendingFile, json);
    }

    public string? GetPendingRestore()
    {
        if (!File.Exists(_pendingFile))
        {
            return null;
        }
        try
        {
            var doc = JsonSerializer.Deserialize<PendingDocument>(File.ReadAllBytes(_pendingFile), JsonOptions);
            return doc is not null && IsValidName(doc.Account) ? doc.Account : null;
        }
        catch (Exception ex) when (ex is JsonException or IOException)
        {
            return null;
        }
    }

    public void ClearPendingRestore() => DeleteFileIfExists(_pendingFile);

    /// <summary>海印启动时检查上次是否异常退出：若 <c>pending.json</c> 还在就切回那个账号并删掉文件。</summary>
    public async Task<string?> RecoverPendingAsync(CancellationToken ct = default)
    {
        if (!File.Exists(_pendingFile))
        {
            return null;
        }
        using var _ = await AcquireLockAsync(forOwner: null, ct: ct).ConfigureAwait(false);
        var name = GetPendingRestore();
        if (name is null)
        {
            ClearPendingRestore();
            return null;
        }
        if (!Exists(name))
        {
            ClearPendingRestore();
            return null;
        }
        Activate(name);
        ClearPendingRestore();
        return name;
    }

    // ---------------- 跨进程互斥与租约 ----------------

    /// <summary>持有 <c>switch.lock</c> 的句柄；释放即放锁。</summary>
    public sealed class SwitchLock : IDisposable
    {
        private FileStream? _stream;

        internal SwitchLock(FileStream stream) => _stream = stream;

        public void Dispose()
        {
            Interlocked.Exchange(ref _stream, null)?.Dispose();
        }
    }

    internal readonly record struct Lease(DateTimeOffset Until, string? Owner);

    /// <summary>
    /// 独占打开 <c>accounts/agy/switch.lock</c> 并等待不兼容的租约过期。
    /// 同一 <paramref name="forOwner"/> 可以连开不互等；换别的账号或排他操作（<paramref name="forOwner"/> 为 null）要等租约到期。
    /// </summary>
    public async Task<SwitchLock> AcquireLockAsync(string? forOwner = null, TimeSpan? timeout = null, CancellationToken ct = default)
    {
        Directory.CreateDirectory(_root);
        var deadline = _clock.GetUtcNow() + (timeout ?? DefaultLockTimeout);
        while (true)
        {
            ct.ThrowIfCancellationRequested();
            FileStream? stream = null;
            try
            {
                stream = new FileStream(_lockFile, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None);
            }
            catch (IOException)
            {
                // 另一处正在持锁
            }
            if (stream is not null)
            {
                var lease = ReadLease();
                var now = _clock.GetUtcNow();
                if (!ShouldWaitForLease(lease, forOwner, now))
                {
                    return new SwitchLock(stream);
                }
                // 先放开文件锁再等租约，免得同账号的并发启动被挡住
                stream.Dispose();
                if (now >= deadline)
                {
                    throw new InvalidOperationException("等待另一个 agy 账号操作超时，请稍后再试。");
                }
                var remaining = lease.Until - now;
                var left = deadline - now;
                var wait = remaining < left ? remaining : left;
                if (wait > TimeSpan.FromMilliseconds(100))
                {
                    wait = TimeSpan.FromMilliseconds(100);
                }
                if (wait > TimeSpan.Zero)
                {
                    await Task.Delay(wait, _clock, ct).ConfigureAwait(false);
                }
                continue;
            }
            var current = _clock.GetUtcNow();
            if (current >= deadline)
            {
                throw new InvalidOperationException("等待另一个 agy 账号操作超时，请稍后再试。");
            }
            var step = deadline - current;
            if (step > TimeSpan.FromMilliseconds(50))
            {
                step = TimeSpan.FromMilliseconds(50);
            }
            if (step > TimeSpan.Zero)
            {
                await Task.Delay(step, _clock, ct).ConfigureAwait(false);
            }
        }
    }

    public SwitchLock AcquireLock(string? forOwner = null, TimeSpan? timeout = null, CancellationToken ct = default) =>
        AcquireLockAsync(forOwner, timeout, ct).GetAwaiter().GetResult();

    /// <summary>写租约（默认 6 秒）：启动 agy 进程后调用。</summary>
    public void SetLease(TimeSpan? duration = null, string? owner = null)
    {
        var until = _clock.GetUtcNow() + (duration ?? LaunchLease);
        var text = string.IsNullOrWhiteSpace(owner)
            ? until.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture)
            : $"{until.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture)}\n{owner.Trim()}";
        WriteFileAtomic(_leaseFile, Encoding.UTF8.GetBytes(text));
    }

    internal static bool ShouldWaitForLease(Lease lease, string? forOwner, DateTimeOffset now)
    {
        if (lease.Until <= now)
        {
            return false;
        }
        return string.IsNullOrEmpty(forOwner) || !string.Equals(lease.Owner, forOwner, StringComparison.Ordinal);
    }

    internal Lease ReadLease()
    {
        if (!File.Exists(_leaseFile))
        {
            return new Lease(DateTimeOffset.MinValue, null);
        }
        try
        {
            var lines = File.ReadAllText(_leaseFile, Encoding.UTF8)
                .Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries);
            if (lines.Length == 0 || !long.TryParse(lines[0].Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out var ms))
            {
                return new Lease(DateTimeOffset.MinValue, null);
            }
            var owner = lines.Length >= 2 && !string.IsNullOrWhiteSpace(lines[1]) ? lines[1].Trim() : null;
            return new Lease(DateTimeOffset.FromUnixTimeMilliseconds(ms), owner);
        }
        catch (IOException)
        {
            return new Lease(DateTimeOffset.MinValue, null);
        }
    }

    // ---------------- 内部工具 ----------------

    private bool IsAlreadyActive(AgyProfile profile, AgyToken vaultToken)
    {
        var unifiedRaw = _store.Read(UnifiedTarget);
        var legacyRaw = _store.Read(LegacyTarget);
        var current = Pick(unifiedRaw, legacyRaw);
        if (current is null || current.Kind != profile.Kind || !current.Token.RawEquals(vaultToken))
        {
            return false;
        }
        // 另一种条目还留着就不算干净激活，需要清掉
        if (profile.Kind == AgyLoginKind.Unified && legacyRaw is not null)
        {
            return false;
        }
        if (profile.Kind == AgyLoginKind.Legacy && unifiedRaw is not null)
        {
            return false;
        }
        if (profile.Kind == AgyLoginKind.Legacy)
        {
            return !File.Exists(_liveSessionFlag);
        }
        var copy = SessionFlagCopyPath(profile.Name);
        var copyExists = File.Exists(copy);
        var liveExists = File.Exists(_liveSessionFlag);
        if (copyExists != liveExists)
        {
            return false;
        }
        return !copyExists || File.ReadAllBytes(copy).AsSpan().SequenceEqual(File.ReadAllBytes(_liveSessionFlag));
    }

    private void SyncSessionFlagCopy(string name, AgyLoginKind kind)
    {
        var copy = SessionFlagCopyPath(name);
        if (kind == AgyLoginKind.Legacy)
        {
            DeleteFileIfExists(copy);
            return;
        }
        if (File.Exists(_liveSessionFlag))
        {
            var bytes = File.ReadAllBytes(_liveSessionFlag);
            if (!File.Exists(copy) || !File.ReadAllBytes(copy).AsSpan().SequenceEqual(bytes))
            {
                WriteFileAtomic(copy, bytes);
            }
        }
    }

    private void ApplySessionFlagFor(AgyProfile profile)
    {
        if (profile.Kind == AgyLoginKind.Legacy)
        {
            DeleteFileIfExists(_liveSessionFlag);
            return;
        }
        var copy = SessionFlagCopyPath(profile.Name);
        if (File.Exists(copy))
        {
            WriteFileAtomic(_liveSessionFlag, File.ReadAllBytes(copy));
        }
        else
        {
            DeleteFileIfExists(_liveSessionFlag);
        }
    }

    private void TryRestore(AgySnapshot backup)
    {
        try
        {
            Restore(backup);
        }
#pragma warning disable CA1031 // 回滚失败不再遮盖原始异常
        catch (Exception)
#pragma warning restore CA1031
        {
        }
    }

    private static bool IsNewer(DateTimeOffset? candidate, DateTimeOffset? existing)
    {
        if (candidate is null)
        {
            return false;
        }
        return existing is null || candidate.Value > existing.Value;
    }

    private static string NextName(IReadOnlyList<AgyProfile> profiles)
    {
        var used = profiles.Select(p => p.Name).ToHashSet(StringComparer.Ordinal);
        var n = 1;
        while (used.Contains("agy-" + n.ToString(CultureInfo.InvariantCulture)))
        {
            n++;
        }
        return "agy-" + n.ToString(CultureInfo.InvariantCulture);
    }

    private List<AgyProfile> LoadProfiles()
    {
        if (!File.Exists(_profilesFile))
        {
            return [];
        }
        try
        {
            var doc = JsonSerializer.Deserialize<ProfilesDocument>(File.ReadAllBytes(_profilesFile), JsonOptions);
            return doc?.Profiles?.Where(p => IsValidName(p.Name)).ToList() ?? [];
        }
        catch (Exception ex) when (ex is JsonException or IOException)
        {
            return [];
        }
    }

    private void SaveProfiles(List<AgyProfile> profiles)
    {
        var json = JsonSerializer.SerializeToUtf8Bytes(new ProfilesDocument(profiles), JsonOptions);
        WriteFileAtomic(_profilesFile, json);
    }

    private static void WriteFileAtomic(string path, byte[] bytes)
    {
        var dir = Path.GetDirectoryName(path)!;
        Directory.CreateDirectory(dir);
        var tmp = Path.Combine(dir, $".{Path.GetFileName(path)}.{Guid.NewGuid():N}.tmp");
        try
        {
            File.WriteAllBytes(tmp, bytes);
            File.Move(tmp, path, overwrite: true);
        }
        catch
        {
            DeleteFileIfExists(tmp);
            throw;
        }
    }

    private static void DeleteFileIfExists(string path)
    {
        if (File.Exists(path))
        {
            File.Delete(path);
        }
    }

    private static string ShortHash(string path) =>
        Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(path.ToUpperInvariant())))[..8].ToLowerInvariant();

    private sealed record ProfilesDocument(List<AgyProfile> Profiles);
    private sealed record PendingDocument(string Account);
}
