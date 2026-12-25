using System.Diagnostics;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Imaging;

namespace Haiyin.App.Views;

/// <summary>图片缩略图加载与大图预览（对话页与右栏关联文件共用）。</summary>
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

    public static async Task ShowAsync(XamlRoot root, ElementTheme theme, string path)
    {
        var image = new Image { Stretch = Microsoft.UI.Xaml.Media.Stretch.Uniform, MaxHeight = 620, MaxWidth = 860 };
        await LoadAsync(image, path, 0);
        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = Path.GetFileName(path),
            Content = image,
            PrimaryButtonText = "用默认程序打开",
            CloseButtonText = "关闭",
            DefaultButton = ContentDialogButton.Close,
        };
        dialog.Resources["ContentDialogMaxWidth"] = 960.0;
        if (await Ui.ShowDialogAsync(dialog) == ContentDialogResult.Primary)
        {
            OpenWithDefault(path);
        }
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
