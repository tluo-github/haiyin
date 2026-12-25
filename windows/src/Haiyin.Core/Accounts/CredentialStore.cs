using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;

namespace Haiyin.Core.Accounts;

/// <summary>Windows 凭据管理器读写接口（按原始字节整份搬运，不改编码；单测可用内存替身）。</summary>
public interface ICredentialStore
{
    /// <summary>读取指定目标的凭据原始字节；条目不存在返回 null。</summary>
    byte[]? Read(string target);

    /// <summary>写入或覆盖指定目标的凭据原始字节。</summary>
    void Write(string target, string userName, byte[] blob);

    /// <summary>删除指定目标的凭据；条目不存在时静默忽略。</summary>
    void Delete(string target);
}

/// <summary>
/// Windows 凭据管理器实现（advapi32 CredReadW / CredWriteW / CredDeleteW / CredFree）。
/// 固定使用 GENERIC 类型与 LocalMachine 持久化，与 agy（go-keyring）写入格式一致。
/// </summary>
public sealed class WindowsCredentialStore : ICredentialStore
{
    private const uint CredTypeGeneric = 1;
    private const uint CredPersistLocalMachine = 2;
    private const int ErrorNotFound = 1168;

    public byte[]? Read(string target)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(target);
        if (!CredReadW(target, CredTypeGeneric, 0, out var ptr))
        {
            var err = Marshal.GetLastPInvokeError();
            if (err == ErrorNotFound)
            {
                return null;
            }
            throw new Win32Exception(err, $"读取本机凭据失败（错误码 {err}）。");
        }
        try
        {
            var cred = Marshal.PtrToStructure<CREDENTIAL>(ptr);
            if (cred.CredentialBlobSize == 0 || cred.CredentialBlob == 0)
            {
                return [];
            }
            var bytes = new byte[cred.CredentialBlobSize];
            Marshal.Copy(cred.CredentialBlob, bytes, 0, bytes.Length);
            return bytes;
        }
        finally
        {
            CredFree(ptr);
        }
    }

    public void Write(string target, string userName, byte[] blob)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(target);
        ArgumentException.ThrowIfNullOrWhiteSpace(userName);
        ArgumentNullException.ThrowIfNull(blob);

        var handle = blob.Length > 0 ? GCHandle.Alloc(blob, GCHandleType.Pinned) : default;
        try
        {
            var cred = new CREDENTIAL
            {
                Type = CredTypeGeneric,
                TargetName = target,
                UserName = userName,
                CredentialBlobSize = (uint)blob.Length,
                CredentialBlob = handle.IsAllocated ? handle.AddrOfPinnedObject() : 0,
                Persist = CredPersistLocalMachine,
            };
            if (!CredWriteW(ref cred, 0))
            {
                var err = Marshal.GetLastPInvokeError();
                throw new Win32Exception(err, $"写入本机凭据失败（错误码 {err}）。");
            }
        }
        finally
        {
            if (handle.IsAllocated)
            {
                handle.Free();
            }
        }
    }

    public void Delete(string target)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(target);
        if (!CredDeleteW(target, CredTypeGeneric, 0))
        {
            var err = Marshal.GetLastPInvokeError();
            if (err == ErrorNotFound)
            {
                return;
            }
            throw new Win32Exception(err, $"删除本机凭据失败（错误码 {err}）。");
        }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct CREDENTIAL
    {
        public uint Flags;
        public uint Type;
        public string? TargetName;
        public string? Comment;
        public FILETIME LastWritten;
        public uint CredentialBlobSize;
        public nint CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public nint Attributes;
        public string? TargetAlias;
        public string? UserName;
    }

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "CredReadW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredReadW(string targetName, uint type, uint flags, out nint credential);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "CredWriteW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredWriteW(ref CREDENTIAL credential, uint flags);

    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode, EntryPoint = "CredDeleteW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredDeleteW(string targetName, uint type, uint flags);

    [DllImport("advapi32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern void CredFree(nint buffer);
}
