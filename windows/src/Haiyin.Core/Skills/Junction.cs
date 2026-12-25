using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Haiyin.Core.Skills;

/// <summary>
/// Windows 目录联接（Junction，等同 <c>mklink /J</c>）：普通用户即可创建，不需要管理员或开发者模式。
/// 直接用 <c>FSCTL_SET_REPARSE_POINT</c> 创建，不经过 cmd，路径里的 % &amp; 等字符不会被解释。
/// 删除只移除联接本身，绝不递归删除目标目录里的文件。
/// </summary>
public static class Junction
{
    private const uint GENERIC_WRITE = 0x40000000;
    private const uint OPEN_EXISTING = 3;
    private const uint FILE_FLAG_BACKUP_SEMANTICS = 0x02000000;
    private const uint FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000;
    private const uint FSCTL_SET_REPARSE_POINT = 0x000900A4;
    private const uint IO_REPARSE_TAG_MOUNT_POINT = 0xA0000003;
    private const string NonInterpretedPrefix = @"\??\";

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "CreateFileW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security, uint creation, uint flags, IntPtr template);

    [DllImport("kernel32.dll", SetLastError = true)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] inBuffer, int inSize, IntPtr outBuffer, int outSize, out int returned, IntPtr overlapped);

    /// <summary>在 <paramref name="linkPath"/> 建一个指向 <paramref name="targetDir"/> 的目录联接（linkPath 不能已存在）。</summary>
    public static void Create(string linkPath, string targetDir)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(linkPath);
        ArgumentException.ThrowIfNullOrWhiteSpace(targetDir);
        var target = Path.TrimEndingDirectorySeparator(Path.GetFullPath(targetDir));
        if (!Directory.Exists(target))
        {
            throw new DirectoryNotFoundException($"目标目录不存在：{target}");
        }
        var link = Path.GetFullPath(linkPath);
        if (Directory.Exists(link) || File.Exists(link))
        {
            throw new IOException($"位置已被占用：{link}");
        }

        Directory.CreateDirectory(Path.GetDirectoryName(link)!);
        Directory.CreateDirectory(link);
        try
        {
            using var handle = CreateFile(link, GENERIC_WRITE, 0, IntPtr.Zero, OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, IntPtr.Zero);
            if (handle.IsInvalid)
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), $"打不开 {link}");
            }
            var buffer = BuildMountPointBuffer(target);
            if (!DeviceIoControl(handle, FSCTL_SET_REPARSE_POINT, buffer, buffer.Length, IntPtr.Zero, 0, out _, IntPtr.Zero))
            {
                throw new Win32Exception(Marshal.GetLastWin32Error(), $"创建目录联接失败：{link}");
            }
        }
        catch
        {
            // 失败时只删掉刚建的空目录。
            Directory.Delete(link, recursive: false);
            throw;
        }
    }

    /// <summary>是否为目录联接 / 符号链接等重解析点。</summary>
    public static bool IsLink(string path)
    {
        try
        {
            var info = new DirectoryInfo(path);
            return info.Exists && info.Attributes.HasFlag(FileAttributes.ReparsePoint);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return false;
        }
    }

    /// <summary>联接指向的目录（规范化后的完整路径）；不是联接返回 null。</summary>
    public static string? Target(string path)
    {
        if (!IsLink(path))
        {
            return null;
        }
        var target = new DirectoryInfo(path).LinkTarget;
        if (string.IsNullOrEmpty(target))
        {
            return null;
        }
        if (target.StartsWith(NonInterpretedPrefix, StringComparison.Ordinal))
        {
            target = target[NonInterpretedPrefix.Length..];
        }
        return Path.TrimEndingDirectorySeparator(Path.GetFullPath(target));
    }

    /// <summary>是否是指向 <paramref name="targetDir"/> 的联接。</summary>
    public static bool PointsTo(string linkPath, string targetDir) =>
        Target(linkPath) is { } t &&
        string.Equals(t, Path.TrimEndingDirectorySeparator(Path.GetFullPath(targetDir)), StringComparison.OrdinalIgnoreCase);

    /// <summary>只删除联接本身（非递归），不是联接则拒绝删除，返回是否删了。</summary>
    public static bool Remove(string linkPath)
    {
        if (!IsLink(linkPath))
        {
            return false;
        }
        Directory.Delete(linkPath, recursive: false);
        return true;
    }

    /// <summary>REPARSE_DATA_BUFFER（MountPointReparseBuffer）：替代名 <c>\??\C:\x</c> 与显示名 <c>C:\x</c>。</summary>
    private static byte[] BuildMountPointBuffer(string target)
    {
        var substitute = Encoding.Unicode.GetBytes(NonInterpretedPrefix + target);
        var print = Encoding.Unicode.GetBytes(target);
        // PathBuffer：替代名 + \0 + 显示名 + \0
        var pathBufferLength = substitute.Length + 2 + print.Length + 2;
        var dataLength = 8 + pathBufferLength; // 四个 USHORT 偏移 / 长度 + PathBuffer
        var buffer = new byte[8 + dataLength];
        using var ms = new MemoryStream(buffer);
        using var w = new BinaryWriter(ms);
        w.Write(IO_REPARSE_TAG_MOUNT_POINT);
        w.Write((ushort)dataLength);
        w.Write((ushort)0);                        // Reserved
        w.Write((ushort)0);                        // SubstituteNameOffset
        w.Write((ushort)substitute.Length);        // SubstituteNameLength
        w.Write((ushort)(substitute.Length + 2));  // PrintNameOffset
        w.Write((ushort)print.Length);             // PrintNameLength
        w.Write(substitute);
        w.Write((ushort)0);
        w.Write(print);
        w.Write((ushort)0);
        return buffer;
    }
}
