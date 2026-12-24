using System.Runtime.InteropServices;
using Microsoft.Windows.Storage.Pickers;

namespace Haiyin.App.Views;

/// <summary>
/// 文件 / 文件夹选择框：用 Windows App SDK 的 <c>Microsoft.Windows.Storage.Pickers</c>（按窗口 Id 打开，
/// 非打包桌面程序可用）。老的 <c>Windows.Storage.Pickers</c> 在本 App 里会静默不弹。
/// 打不开时抛 <see cref="InvalidOperationException"/>，由调用方提示。
/// </summary>
internal static class Pickers
{
    public static async Task<string?> PickFolderAsync()
    {
        try
        {
            var picker = new FolderPicker(App.MainWindow!.AppWindow.Id) { SuggestedStartLocation = PickerLocationId.DocumentsLibrary };
            var result = await picker.PickSingleFolderAsync();
            return result?.Path;
        }
        catch (COMException ex)
        {
            throw new InvalidOperationException($"打不开文件夹选择框：{ex.Message}", ex);
        }
    }

    public static async Task<IReadOnlyList<string>> PickFilesAsync()
    {
        try
        {
            var picker = new FileOpenPicker(App.MainWindow!.AppWindow.Id) { SuggestedStartLocation = PickerLocationId.DocumentsLibrary };
            picker.FileTypeFilter.Add("*");
            var results = await picker.PickMultipleFilesAsync();
            return results?.Select(r => r.Path).ToList() ?? [];
        }
        catch (COMException ex)
        {
            throw new InvalidOperationException($"打不开文件选择框：{ex.Message}", ex);
        }
    }
}
