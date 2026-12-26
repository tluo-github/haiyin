using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;

namespace Haiyin.App.Views;

/// <summary>图片缩略图加载与极简灯箱预览（对话页与右栏关联文件共用）。</summary>
internal static class ImagePreview
{
    public static async Task LoadAsync(Image target, string path, int decodeHeight)
    {
        try
        {
            var bitmap = new BitmapImage { DecodePixelHeight = decodeHeight };
            await using var stream = File.OpenRead(path);
            await bitmap.SetSourceAsync(stream.AsRandomAccessStream());
            target.Source = bitmap;
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or System.Runtime.InteropServices.COMException)
        {
            // 图片读不了就不显示缩略图。
        }
    }

    public static Task ShowAsync(XamlRoot root, ElementTheme theme, string path)
    {
        _ = root;
        _ = theme;
        if (App.MainWindow is { } window)
        {
            return window.OpenImageLightboxAsync(path);
        }
        _ = OpenWithDefault(path);
        return Task.CompletedTask;
    }

    /// <summary>用默认程序打开文件；失败返回 false。</summary>
    public static bool OpenWithDefault(string path)
    {
        try
        {
            using var _ = Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
            return true;
        }
        catch (Exception ex) when (ex is System.ComponentModel.Win32Exception or InvalidOperationException or FileNotFoundException)
        {
            return false;
        }
    }
}
