using System.Runtime.InteropServices;

namespace Haiyin.App.Services;

/// <summary>
/// 任务栏右下角的托盘图标：左键打开窗口，右键菜单「打开海印 / 退出海印」。
/// 消息收在主窗口的子类过程里；资源管理器重启后自动补挂图标。
/// </summary>
internal sealed class TrayIcon : IDisposable
{
    private const uint IconId = 1;
    private const uint CallbackMessage = 0x8000 + 1; // WM_APP + 1
    private const uint WmQueryEndSession = 0x0011;
    private const uint WmEndSession = 0x0016;
    private const uint WmLButtonUp = 0x0202;
    private const uint WmRButtonUp = 0x0205;
    private const uint NimAdd = 0, NimModify = 1, NimDelete = 2;
    private const uint NifMessage = 1, NifIcon = 2, NifTip = 4, NifInfo = 0x10;
    private const nuint MenuOpen = 1, MenuExit = 2;

    private readonly IntPtr _hwnd;
    private readonly IntPtr _icon;
    private readonly Action _open;
    private readonly Action _exit;
    private readonly Action _endSession;
    private readonly uint _taskbarCreated;
    // 传给系统的回调要一直被引用，否则会被回收
    private readonly SubclassProc _proc;
    private bool _disposed;

    /// <summary>图标是否挂上了；没挂上时关窗应直接退出，免得窗口藏起来找不回。</summary>
    public bool IsVisible { get; private set; }

    public TrayIcon(IntPtr hwnd, string iconPath, Action open, Action exit, Action endSession)
    {
        _hwnd = hwnd;
        _open = open;
        _exit = exit;
        _endSession = endSession;
        _icon = LoadImage(IntPtr.Zero, iconPath, 1, GetSystemMetrics(49), GetSystemMetrics(50), 0x10);
        _taskbarCreated = RegisterWindowMessage("TaskbarCreated");
        _proc = OnMessage;
        if (_icon != IntPtr.Zero && SetWindowSubclass(hwnd, _proc, IconId, 0))
        {
            Add();
        }
    }

    public void ShowHint(string title, string text)
    {
        var data = Data(NifInfo);
        data.InfoTitle = title;
        data.Info = text;
        _ = Shell_NotifyIcon(NimModify, ref data);
    }

    private void Add()
    {
        var data = Data(NifMessage | NifIcon | NifTip);
        IsVisible = Shell_NotifyIcon(NimAdd, ref data);
    }

    private NotifyIconData Data(uint flags) => new()
    {
        Size = (uint)Marshal.SizeOf<NotifyIconData>(),
        Hwnd = _hwnd,
        Id = IconId,
        Flags = flags,
        CallbackMessage = CallbackMessage,
        Icon = _icon,
        Tip = "海印",
        Info = "",
        InfoTitle = "",
    };

    private IntPtr OnMessage(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam, nuint id, nuint refData)
    {
        if (message == CallbackMessage)
        {
            switch ((uint)(lParam.ToInt64() & 0xFFFF))
            {
                case WmLButtonUp:
                    _open();
                    break;
                case WmRButtonUp:
                    ShowMenu();
                    break;
            }
            return IntPtr.Zero;
        }
        if (message == _taskbarCreated)
        {
            Add();
        }
        else if (message == WmQueryEndSession || (message == WmEndSession && wParam != IntPtr.Zero))
        {
            // 关机、注销或安装程序（Restart Manager）要求关闭：随后的关窗直接退出，不能再收进托盘
            _endSession();
        }
        return DefSubclassProc(hwnd, message, wParam, lParam);
    }

    private void ShowMenu()
    {
        var menu = CreatePopupMenu();
        if (menu == IntPtr.Zero)
        {
            return;
        }
        nuint picked;
        try
        {
            _ = AppendMenu(menu, 0, MenuOpen, "打开海印");
            _ = AppendMenu(menu, 0x800, 0, null);
            _ = AppendMenu(menu, 0, MenuExit, "退出海印");
            _ = SetMenuDefaultItem(menu, (uint)MenuOpen, 0);
            _ = GetCursorPos(out var point);
            // 不先置前，点菜单外面菜单不会消失
            _ = NativeMethods.SetForegroundWindow(_hwnd);
            picked = (nuint)TrackPopupMenuEx(menu, 0x100 | 0x2, point.X, point.Y, _hwnd, IntPtr.Zero);
        }
        finally
        {
            _ = DestroyMenu(menu);
        }
        if (picked == MenuOpen)
        {
            _open();
        }
        else if (picked == MenuExit)
        {
            _exit();
        }
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }
        _disposed = true;
        var data = Data(0);
        _ = Shell_NotifyIcon(NimDelete, ref data);
        IsVisible = false;
        _ = RemoveWindowSubclass(_hwnd, _proc, IconId);
        if (_icon != IntPtr.Zero)
        {
            _ = DestroyIcon(_icon);
        }
    }

    private delegate IntPtr SubclassProc(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam, nuint id, nuint refData);

    [StructLayout(LayoutKind.Sequential)]
    private struct NativePoint
    {
        public int X;
        public int Y;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct NotifyIconData
    {
        public uint Size;
        public IntPtr Hwnd;
        public uint Id;
        public uint Flags;
        public uint CallbackMessage;
        public IntPtr Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Tip;
        public uint State;
        public uint StateMask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Info;
        public uint Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string InfoTitle;
        public uint InfoFlags;
        public Guid Guid;
        public IntPtr BalloonIcon;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, EntryPoint = "Shell_NotifyIconW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool Shell_NotifyIcon(uint message, ref NotifyIconData data);

    [DllImport("comctl32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetWindowSubclass(IntPtr hwnd, SubclassProc proc, nuint id, nuint refData);

    [DllImport("comctl32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool RemoveWindowSubclass(IntPtr hwnd, SubclassProc proc, nuint id);

    [DllImport("comctl32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern IntPtr DefSubclassProc(IntPtr hwnd, uint message, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "LoadImageW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern IntPtr LoadImage(IntPtr instance, string name, uint type, int width, int height, uint flags);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int GetSystemMetrics(int index);

    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "RegisterWindowMessageW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern uint RegisterWindowMessage(string name);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern IntPtr CreatePopupMenu();

    [DllImport("user32.dll", CharSet = CharSet.Unicode, EntryPoint = "AppendMenuW")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AppendMenu(IntPtr menu, uint flags, nuint id, string? text);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool SetMenuDefaultItem(IntPtr menu, uint item, uint byPosition);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    private static extern int TrackPopupMenuEx(IntPtr menu, uint flags, int x, int y, IntPtr hwnd, IntPtr parameters);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyMenu(IntPtr menu);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetCursorPos(out NativePoint point);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DestroyIcon(IntPtr icon);
}
