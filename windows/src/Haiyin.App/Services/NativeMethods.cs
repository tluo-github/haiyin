using System.Runtime.InteropServices;

namespace Haiyin.App.Services;

internal static class NativeMethods
{
    internal const int SwRestore = 9;

    internal delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    internal static extern uint GetDpiForWindow(IntPtr hwnd);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool SetForegroundWindow(IntPtr hWnd);

    /// <summary>允许别的进程把自己的窗口提到前台（-1 = 任意进程）。</summary>
    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool AllowSetForegroundWindow(int processId);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    internal static extern int GetWindowTextLengthW(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    internal static extern int GetWindowTextW(IntPtr hWnd, char[] lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    internal static extern int GetClassNameW(IntPtr hWnd, char[] lpClassName, int nMaxCount);

    /// <summary>找到已附着的终端窗口（优先匹配会话标题的 Windows Terminal / 控制台，其次任意可见 Windows Terminal）并置顶。</summary>
    internal static bool TryFocusTerminalWindow(string? sessionTitle)
    {
        var needle = (sessionTitle ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim().TrimStart('-').Trim();
        IntPtr exact = IntPtr.Zero;
        IntPtr fallback = IntPtr.Zero;
        var titleBuf = new char[512];
        var classBuf = new char[128];

        EnumWindows((hwnd, _) =>
        {
            if (!IsWindowVisible(hwnd))
            {
                return true;
            }
            var classLen = GetClassNameW(hwnd, classBuf, classBuf.Length);
            if (classLen <= 0)
            {
                return true;
            }
            var cls = new string(classBuf, 0, classLen);
            var isTerminal = cls is "CASCADIA_HOSTING_WINDOW_CLASS" or "ConsoleWindowClass";
            if (!isTerminal)
            {
                return true;
            }
            var len = GetWindowTextW(hwnd, titleBuf, titleBuf.Length);
            var text = len > 0 ? new string(titleBuf, 0, len) : "";
            if (needle.Length > 0 && text.Contains(needle, StringComparison.OrdinalIgnoreCase))
            {
                exact = hwnd;
                return false;
            }
            if (fallback == IntPtr.Zero && (cls == "CASCADIA_HOSTING_WINDOW_CLASS" || text.Contains("haiyin", StringComparison.OrdinalIgnoreCase)))
            {
                fallback = hwnd;
            }
            return true;
        }, IntPtr.Zero);

        var target = exact != IntPtr.Zero ? exact : fallback;
        if (target == IntPtr.Zero)
        {
            return false;
        }
        if (IsIconic(target))
        {
            _ = ShowWindow(target, SwRestore);
        }
        return SetForegroundWindow(target);
    }
}
