using System.Security;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;

namespace Haiyin.Core.Auth;

/// <summary>
/// 总持设备标识：<c>haiyin:&lt;SHA256(MachineGuid) 前 32 位十六进制&gt;</c>。
/// 带 <c>haiyin:</c> 前缀，同一台 Windows 同时登录知量和海印（同一账号）时互不顶号；只上传哈希，不传原始 MachineGuid。
/// </summary>
public static partial class MachineIdentity
{
    public const string Prefix = "haiyin:";
    public const string FallbackFileName = "machine-id";

    /// <summary>纯函数：MachineGuid 为空时用 <paramref name="fallbackSeed"/> 提供的种子。</summary>
    public static string Compute(string? machineGuid, Func<string> fallbackSeed)
    {
        ArgumentNullException.ThrowIfNull(fallbackSeed);
        var seed = string.IsNullOrWhiteSpace(machineGuid) ? fallbackSeed() : machineGuid.Trim();
        var hash = Convert.ToHexStringLower(SHA256.HashData(Encoding.UTF8.GetBytes(seed)));
        return Prefix + hash[..32];
    }

    /// <summary>本机设备标识：读注册表 MachineGuid，读不到时用数据目录里持久化的随机 UUID。</summary>
    public static string ForThisMachine(HaiyinPaths paths)
    {
        ArgumentNullException.ThrowIfNull(paths);
        return Compute(ReadMachineGuid(), () => LoadOrCreateFallbackSeed(Path.Combine(paths.Root, FallbackFileName)));
    }

    /// <summary>总持服务端的 machine_id 规则。</summary>
    public static bool IsValid(string? machineId) => machineId is not null && MachineIdRegex().IsMatch(machineId);

    /// <summary>设备显示名：<c>海印 · 机器名</c>。</summary>
    public static string DeviceName(string machineName) =>
        string.IsNullOrWhiteSpace(machineName) ? "海印 · Windows" : $"海印 · {machineName.Trim()}";

    internal static string? ReadMachineGuid()
    {
        try
        {
            // 32 位进程也要读 64 位视图，否则会被重定向到 WOW6432Node。
            using var hklm = RegistryKey.OpenBaseKey(RegistryHive.LocalMachine, RegistryView.Registry64);
            using var key = hklm.OpenSubKey(@"SOFTWARE\Microsoft\Cryptography");
            return key?.GetValue("MachineGuid") as string;
        }
        catch (Exception ex) when (ex is SecurityException or UnauthorizedAccessException or IOException)
        {
            return null;
        }
    }

    /// <summary>读取或生成本机持久化的随机 UUID（文件内容不合法时重写）。</summary>
    internal static string LoadOrCreateFallbackSeed(string file)
    {
        if (File.Exists(file) && Guid.TryParse(File.ReadAllText(file).Trim(), out var existing))
        {
            return existing.ToString("D");
        }
        var created = Guid.NewGuid().ToString("D");
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        File.WriteAllText(file, created);
        return created;
    }

    [GeneratedRegex("^[A-Za-z0-9_:-]{8,128}$")]
    private static partial Regex MachineIdRegex();
}
