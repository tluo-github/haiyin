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

    /// <summary>选一个文件（按扩展名过滤，如 ".sqlite"）。</summary>
    public static async Task<string?> PickFileAsync(params string[] extensions)
    {
        try
        {
            var picker = new FileOpenPicker(App.MainWindow!.AppWindow.Id) { SuggestedStartLocation = PickerLocationId.DocumentsLibrary };
            foreach (var ext in extensions.Length == 0 ? ["*"] : extensions)
            {
                picker.FileTypeFilter.Add(ext);
            }
            var result = await picker.PickSingleFileAsync();
            return result?.Path;
        }
        catch (COMException ex)
        {
            throw new InvalidOperationException($"打不开文件选择框：{ex.Message}", ex);
        }
    }

    /// <summary>另存为：返回用户选的保存路径（取消为 null）。</summary>
    public static async Task<string?> PickSaveFileAsync(string suggestedName, string typeLabel, string extension)
    {
        try
        {
            var picker = new FileSavePicker(App.MainWindow!.AppWindow.Id)
            {
                SuggestedStartLocation = PickerLocationId.DocumentsLibrary,
                SuggestedFileName = suggestedName,
                DefaultFileExtension = extension,
            };
            picker.FileTypeChoices.Add(typeLabel, [extension]);
            var result = await picker.PickSaveFileAsync();
            return result?.Path;
        }
        catch (COMException ex)
        {
            throw new InvalidOperationException($"打不开保存对话框：{ex.Message}", ex);
        }
    }
}
