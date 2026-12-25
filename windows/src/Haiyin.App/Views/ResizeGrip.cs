using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>左右拖拽分隔条：暴露 WinUI 3 的 ProtectedCursor，悬停即显示 ↔ 光标。</summary>
public sealed class ResizeGrip : Grid
{
    private InputSystemCursor? _cursor;

    public ResizeGrip()
    {
        Loaded += OnLoaded;
        Unloaded += OnUnloaded;
    }

    private void OnLoaded(object sender, RoutedEventArgs e)
    {
        _cursor ??= InputSystemCursor.Create(InputSystemCursorShape.SizeWestEast);
        ProtectedCursor = _cursor;
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        ProtectedCursor = null;
        _cursor?.Dispose();
        _cursor = null;
    }
}
