using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;

namespace Haiyin.App.Views;

/// <summary>
/// 对话区 / 欢迎页的背景图层（W14）：在宿主 Grid 最底下铺一张 UniformToFill、偏下取景的图，再盖一层按主题、受浓度控制的遮罩。
/// 只用在对话页和欢迎页，左栏 / 右栏 / 其他页保持原样。
/// </summary>
internal sealed class WallpaperLayer
{
    private readonly Grid _host;
    private readonly bool _welcome;
    private readonly Image _image = new() { Stretch = Stretch.UniformToFill, VerticalAlignment = VerticalAlignment.Bottom, HorizontalAlignment = HorizontalAlignment.Center, IsHitTestVisible = false };
    private readonly Rectangle _scrim = new() { IsHitTestVisible = false };
    private string? _loadedPath;

    public WallpaperLayer(Grid host, bool welcome)
    {
        _host = host;
        _welcome = welcome;
        _scrim.Style = Ui.Style("WallpaperScrimStyle");
        var rows = Math.Max(1, host.RowDefinitions.Count);
        var cols = Math.Max(1, host.ColumnDefinitions.Count);
        foreach (var layer in new FrameworkElement[] { _scrim, _image })
        {
            Grid.SetRowSpan(layer, rows);
            Grid.SetColumnSpan(layer, cols);
            layer.Visibility = Visibility.Collapsed;
            host.Children.Insert(0, layer);
        }
    }

    /// <summary>当前是否有可用的背景图（路径已设且文件存在）。</summary>
    public bool IsActive { get; private set; }

    /// <summary>按当前设置刷新；返回是否启用了背景图。</summary>
    public bool Apply()
    {
        var path = App.Services.WallpaperPath;
        IsActive = path is not null && File.Exists(path);
        _image.Visibility = _scrim.Visibility = IsActive ? Visibility.Visible : Visibility.Collapsed;
        if (!IsActive)
        {
            _image.Source = null;
            _loadedPath = null;
            return false;
        }
        var opacity = App.Services.WallpaperOpacity;
        _image.Opacity = opacity;
        // 浓度越低遮罩越厚；欢迎页要干净地展示原图，遮罩更薄
        _scrim.Opacity = _welcome ? 0.05 + ((1 - opacity) * 0.5) : 0.15 + ((1 - opacity) * 0.6);
        if (!string.Equals(_loadedPath, path, StringComparison.OrdinalIgnoreCase))
        {
            _loadedPath = path;
            _ = LoadAsync(path!);
        }
        return true;
    }

    private async Task LoadAsync(string path)
    {
        try
        {
            // 解码宽度封顶，避免大照片占太多内存
            var bitmap = new BitmapImage { DecodePixelWidth = 2560 };
            await using var stream = File.OpenRead(path);
            await bitmap.SetSourceAsync(stream.AsRandomAccessStream());
            if (string.Equals(_loadedPath, path, StringComparison.OrdinalIgnoreCase))
            {
                _image.Source = bitmap;
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException)
        {
            // 图读不了就当没有背景图
            _image.Visibility = _scrim.Visibility = Visibility.Collapsed;
        }
    }
}
