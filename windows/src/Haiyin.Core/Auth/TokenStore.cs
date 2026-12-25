using System.Security.Cryptography;
using System.Text.Json;

namespace Haiyin.Core.Auth;

/// <summary>总持登录凭据。令牌只发往登录时的 <see cref="BaseUrl"/>。</summary>
public sealed record ZongchiCredential
{
    public required string Token { get; init; }
    public required string BaseUrl { get; init; }
    public string? UserId { get; init; }
    public string? Email { get; init; }
    public string? Name { get; init; }
    public DateTimeOffset SignedInAt { get; init; }

    /// <summary>界面上显示的账号名：昵称优先，其次邮箱。</summary>
    public string DisplayName => !string.IsNullOrWhiteSpace(Name) ? Name! : !string.IsNullOrWhiteSpace(Email) ? Email! : "已登录";

    /// <summary>令牌绝不出现在日志或调试输出里。</summary>
    public override string ToString() => $"ZongchiCredential {{ BaseUrl = {BaseUrl}, UserId = {UserId}, Token = *** }}";
}

/// <summary>凭据存储抽象（便于单测替换）。</summary>
public interface ITokenStore
{
    ZongchiCredential? Load();

    void Save(ZongchiCredential credential);

    void Clear();
}

/// <summary>
/// DPAPI 加密存储：<c>ProtectedData.Protect(..., DataProtectionScope.CurrentUser)</c> 写入 <c>%USERPROFILE%\.haiyin\auth.dat</c>。
/// 只有当前 Windows 用户能解开；文件损坏或换了用户时视为未登录。
/// </summary>
public sealed class DpapiTokenStore : ITokenStore
{
    public const string FileName = "auth.dat";

    private static readonly byte[] Entropy = "haiyin.zongchi.auth.v1"u8.ToArray();
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    public DpapiTokenStore(string filePath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(filePath);
        FilePath = Path.GetFullPath(filePath);
    }

    public DpapiTokenStore(HaiyinPaths paths)
        : this(Path.Combine((paths ?? throw new ArgumentNullException(nameof(paths))).Root, FileName))
    {
    }

    public string FilePath { get; }

    public ZongchiCredential? Load()
    {
        if (!File.Exists(FilePath))
        {
            return null;
        }
        byte[]? plain = null;
        try
        {
            plain = ProtectedData.Unprotect(File.ReadAllBytes(FilePath), Entropy, DataProtectionScope.CurrentUser);
            var credential = JsonSerializer.Deserialize<ZongchiCredential>(plain, JsonOptions);
            return string.IsNullOrWhiteSpace(credential?.Token) || string.IsNullOrWhiteSpace(credential.BaseUrl) ? null : credential;
        }
        catch (Exception ex) when (ex is CryptographicException or JsonException or IOException or UnauthorizedAccessException)
        {
            return null;
        }
        finally
        {
            if (plain is not null)
            {
                CryptographicOperations.ZeroMemory(plain);
            }
        }
    }

    public void Save(ZongchiCredential credential)
    {
        ArgumentNullException.ThrowIfNull(credential);
        ArgumentException.ThrowIfNullOrWhiteSpace(credential.Token);

        var plain = JsonSerializer.SerializeToUtf8Bytes(credential, JsonOptions);
        try
        {
            var cipher = ProtectedData.Protect(plain, Entropy, DataProtectionScope.CurrentUser);
            Directory.CreateDirectory(Path.GetDirectoryName(FilePath)!);
            // 先写临时文件再替换，避免写一半断电留下坏文件。
            var temp = FilePath + ".tmp";
            File.WriteAllBytes(temp, cipher);
            File.Move(temp, FilePath, overwrite: true);
        }
        finally
        {
            CryptographicOperations.ZeroMemory(plain);
        }
    }

    public void Clear()
    {
        if (File.Exists(FilePath))
        {
            File.Delete(FilePath);
        }
    }
}
