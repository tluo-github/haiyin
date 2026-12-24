using System.ComponentModel;
using Haiyin.Core.Models;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Windows.Storage.Pickers;

namespace Haiyin.App.Views;

public sealed partial class NewChatPage : Page
{
    private readonly DispatcherQueue _ui = DispatcherQueue.GetForCurrentThread();

    public NewChatPage()
    {
        InitializeComponent();
        ToolButtons.SelectedIndex = 0;
        ErrorBar.IsOpen = false;

        foreach (var ws in App.Services.Workspaces?.List() ?? [])
        {
            var button = new Button { Content = ws.Name, Tag = ws.Path, Padding = new Thickness(10, 4, 10, 4) };
            ToolTipService.SetToolTip(button, ws.Path);
            button.Click += (_, _) => FolderBox.Text = ws.Path;
            RecentList.Items.Add(button);
        }

        Loaded += (_, _) =>
        {
            App.Services.EnvironmentChanged += OnEnvironmentChanged;
            UpdateReadiness();
            if (App.Services.LastEnvironment is null)
            {
                _ = App.Services.RefreshEnvironmentAsync();
            }
        };
        Unloaded += (_, _) => App.Services.EnvironmentChanged -= OnEnvironmentChanged;
    }

    private SessionTool SelectedTool => ToolButtons.SelectedIndex == 1 ? SessionTool.Agy : SessionTool.Claude;

    private void OnEnvironmentChanged(object? sender, EventArgs e) => _ui.TryEnqueue(UpdateReadiness);

    private void OnToolChanged(object sender, SelectionChangedEventArgs e) => UpdateReadiness();

    private void OnInputChanged(object sender, TextChangedEventArgs e) => UpdateReadiness();

    /// <summary>选中的工具还缺什么（null 表示可以开始）。</summary>
    private static string? MissingFor(SessionTool tool)
    {
        var r = App.Services.LastEnvironment;
        if (r is null)
        {
            return null;
        }
        var missing = new List<string>();
        if (tool == SessionTool.Claude)
        {
            if (!r.Claude.Installed) missing.Add("安装 Claude Code");
            if (r.GitBashPath is null) missing.Add("安装 Git（含 Git Bash）");
            if (r.Claude.Installed && r.ClaudeAuth?.LoggedIn != true) missing.Add("完成官方登录");
            if (!r.ClaudeHooks.Installed) missing.Add("接入状态 hooks");
        }
        else
        {
            if (!r.Agy.Installed) missing.Add("安装 agy");
            if (!r.AgyHooks.Installed) missing.Add("接入状态 hooks");
        }
        return missing.Count == 0 ? null : "还需要：" + string.Join("、", missing);
    }

    private void UpdateReadiness()
    {
        var missing = MissingFor(SelectedTool);
        ReadyBar.IsOpen = missing is not null;
        ReadyBar.Message = missing ?? "";
        StartButton.IsEnabled = missing is null && Directory.Exists(FolderBox.Text.Trim()) && App.Services.Hosting is not null;
    }

    private async void OnPickFolderClick(object sender, RoutedEventArgs e)
    {
        var picker = new FolderPicker { SuggestedStartLocation = PickerLocationId.DocumentsLibrary };
        picker.FileTypeFilter.Add("*");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(App.MainWindow!));
        var folder = await picker.PickSingleFolderAsync();
        if (folder is not null)
        {
            FolderBox.Text = folder.Path;
        }
    }

    private void OnOpenToolsClick(object sender, RoutedEventArgs e) => Frame.Navigate(typeof(ToolsPage));

    private void OnStartClick(object sender, RoutedEventArgs e)
    {
        var hosting = App.Services.Hosting;
        if (hosting is null)
        {
            return;
        }
        ErrorBar.IsOpen = false;
        StartingRing.IsActive = true;
        StartButton.IsEnabled = false;
        try
        {
            var message = MessageBox.Text.Trim();
            var session = hosting.StartNew(SelectedTool, FolderBox.Text.Trim(), message.Length == 0 ? null : message);
            App.MainWindow?.RefreshSidebar();
            Frame.Navigate(typeof(ChatPage), session.Id);
        }
        catch (Exception ex) when (ex is InvalidOperationException or IOException or Win32Exception or ArgumentException or InvalidDataException)
        {
            ErrorBar.Title = "没能启动";
            ErrorBar.Message = ex.Message;
            ErrorBar.IsOpen = true;
            UpdateReadiness();
        }
        finally
        {
            StartingRing.IsActive = false;
        }
    }
}
