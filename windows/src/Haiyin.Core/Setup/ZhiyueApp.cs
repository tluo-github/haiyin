using System.ComponentModel;
using System.Diagnostics;

namespace Haiyin.Core.Setup;

/// <summary>
/// 检测与唤起 Windows 版「指月（Zhiyue）」Markdown 阅读器（只读本地路径，不联网、不改配置）。
/// </summary>
public static class ZhiyueApp
{
    public const string OpenModeInApp = "in_app";
    public const string OpenModeZhiyue = "zhiyue";

    /// <summary>按常见安装位置查找 <c>Zhiyue.exe</c>；未安装返回 null。</summary>
    public static string? FindExecutable(Func<string, string?>? getEnvironment = null)
    {
        var env = getEnvironment ?? Environment.GetEnvironmentVariable;
        var candidates = new List<string>();
        if (env("LOCALAPPDATA") is { Length: > 0 } localAppData)
        {
            candidates.Add(Path.Combine(localAppData, "Programs", "Zhiyue", "Zhiyue.exe"));
        }
        if (env("ProgramFiles") is { Length: > 0 } pf)
        {
            candidates.Add(Path.Combine(pf, "Zhiyue", "Zhiyue.exe"));
        }
        if (env("ProgramFiles(x86)") is { Length: > 0 } pf86)
        {
            candidates.Add(Path.Combine(pf86, "Zhiyue", "Zhiyue.exe"));
        }
        foreach (var path in candidates)
        {
            if (File.Exists(path))
            {
                return path;
            }
        }
        if (env("PATH") is { Length: > 0 } pathVar)
        {
            foreach (var raw in pathVar.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
            {
                var dir = raw.Trim().Trim('"');
                if (dir.Length == 0)
                {
                    continue;
                }
                var candidate = Path.Combine(dir, "Zhiyue.exe");
                if (File.Exists(candidate))
                {
                    return candidate;
                }
            }
        }
        return null;
    }

    public static bool IsInstalled(Func<string, string?>? getEnvironment = null) => FindExecutable(getEnvironment) is not null;

    /// <summary>用指月打开指定 Markdown 文件；未安装或启动失败返回 false。</summary>
    public static bool Open(string filePath, string? executableOverride = null)
    {
        if (string.IsNullOrWhiteSpace(filePath))
        {
            return false;
        }
        var exe = executableOverride ?? FindExecutable();
        if (string.IsNullOrWhiteSpace(exe) || !File.Exists(exe))
        {
            return false;
        }
        try
        {
            var psi = new ProcessStartInfo(exe) { UseShellExecute = false };
            psi.ArgumentList.Add(filePath);
            using var _ = Process.Start(psi);
            return true;
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException)
        {
            return false;
        }
    }
}
