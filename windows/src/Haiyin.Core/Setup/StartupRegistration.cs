using Microsoft.Win32;

namespace Haiyin.Core.Setup;

/// <summary>用户级开机启动项注册表读写接口（单测可用内存替身，不碰真实注册表）。</summary>
public interface IStartupRegistryStore
{
    string? Read(string valueName);
    void Write(string valueName, string value);
    void Delete(string valueName);
}

/// <summary>写入 <c>HKCU\Software\Microsoft\Windows\CurrentVersion\Run</c>（免管理员权限）。</summary>
public sealed class WindowsStartupRegistryStore : IStartupRegistryStore
{
    public const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";

    public string? Read(string valueName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(valueName);
        using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: false);
        return key?.GetValue(valueName) as string;
    }

    public void Write(string valueName, string value)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(valueName);
        ArgumentNullException.ThrowIfNull(value);
        using var key = Registry.CurrentUser.CreateSubKey(RunKeyPath, writable: true)
            ?? throw new IOException("无法打开当前用户的开机启动注册表项。");
        key.SetValue(valueName, value, RegistryValueKind.String);
    }

    public void Delete(string valueName)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(valueName);
        using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: true);
        if (key?.GetValue(valueName) is not null)
        {
            key.DeleteValue(valueName, throwOnMissingValue: false);
        }
    }
}

/// <summary>
/// 海印开机自动启动（W24）：写 <c>HKCU\...\Run\Haiyin</c> 为 <c>"&lt;exe 绝对路径&gt;" --minimized</c>，
/// 关闭时仅删除 <c>Haiyin</c> 键值，不碰其他启动项。
/// </summary>
public sealed class StartupRegistration(IStartupRegistryStore? store = null)
{
    public const string ValueName = "Haiyin";
    public const string MinimizedArgument = "--minimized";

    private readonly IStartupRegistryStore _store = store ?? new WindowsStartupRegistryStore();

    /// <summary>拼装写入注册表的启动命令行（给可执行文件路径加双引号防空格）。</summary>
    public static string BuildCommand(string executablePath)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(executablePath);
        var trimmed = executablePath.Trim().Trim('"');
        if (trimmed.Length == 0 || trimmed.IndexOfAny(['\r', '\n', '"']) >= 0)
        {
            throw new ArgumentException("可执行文件路径无效。", nameof(executablePath));
        }
        return $"\"{trimmed}\" {MinimizedArgument}";
    }

    /// <summary>启动参数里是否包含 <c>--minimized</c>（静默收进右下角托盘）。</summary>
    public static bool IsMinimizedLaunch(IEnumerable<string>? args) =>
        args?.Any(a => string.Equals(a?.Trim(), MinimizedArgument, StringComparison.OrdinalIgnoreCase)) == true;

    public bool IsEnabled() => !string.IsNullOrWhiteSpace(_store.Read(ValueName));

    public void Enable(string executablePath) => _store.Write(ValueName, BuildCommand(executablePath));

    public void Disable() => _store.Delete(ValueName);

    public void SetEnabled(bool enabled, string executablePath)
    {
        if (enabled)
        {
            Enable(executablePath);
        }
        else
        {
            Disable();
        }
    }
}
