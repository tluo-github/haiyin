using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using Haiyin.Core;

namespace Haiyin.App.Services;

/// <summary>
/// 安装程序自带的「不信任联接」防护会传给它拉起的海印，再传给 claude / agy：技能和副账号用的目录联接全都读不了。
/// 防护开了就关不掉，只能经资源管理器重新打开一次海印（由桌面拉起，不带这个防护）。
/// </summary>
internal static class RedirectionGuard
{
    private const int ProcessRedirectionTrustPolicy = 16;

    /// <summary>当前进程是否带着防护；系统不支持这项查询时返回 false。</summary>
    public static bool IsActive =>
        GetProcessMitigationPolicy(GetCurrentProcess(), ProcessRedirectionTrustPolicy, out var flags, sizeof(uint)) && (flags & 1) != 0;

    /// <summary>需要时重新打开海印；返回 true 表示已交给新进程，自己该退出。自测实例（自定义数据目录）不处理。</summary>
    public static bool RelaunchIfNeeded(HaiyinPaths paths)
    {
        if (!IsActive || Environment.GetEnvironmentVariable(HaiyinPaths.BaseDirEnvironmentVariable) is { Length: > 0 }
            || Environment.ProcessPath is not { } exe)
        {
            return false;
        }
        try
        {
            // 刚重开过还带着防护就不再试，免得反复重启
            var stamp = Path.Combine(paths.Root, "state", "relaunch.stamp");
            if (File.Exists(stamp) && DateTime.UtcNow - File.GetLastWriteTimeUtc(stamp) < TimeSpan.FromMinutes(1))
            {
                return false;
            }
            Directory.CreateDirectory(Path.GetDirectoryName(stamp)!);
            File.WriteAllText(stamp, "");
            using var _ = Process.Start(new ProcessStartInfo("explorer.exe") { ArgumentList = { exe }, UseShellExecute = false });
            return true;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or Win32Exception)
        {
            return false;
        }
    }

    [DllImport("kernel32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetProcessMitigationPolicy(IntPtr process, int policy, out uint flags, nint length);
}
