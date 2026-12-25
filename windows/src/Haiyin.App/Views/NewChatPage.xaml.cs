using System.ComponentModel;
using Haiyin.Core.Models;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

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

    /// <summary>从工作区「+ 新建会话」进来时带着目录，直接预填。</summary>
    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        if (e?.Parameter is string { Length: > 0 } folder)
        {
            FolderBox.Text = folder;
        }
    }

    private SessionTool SelectedTool => ToolButtons.SelectedIndex == 1 ? SessionTool.Agy : SessionTool.Claude;

    private void OnEnvironmentChanged(object? sender, EventArgs e) => _ui.TryEnqueue(UpdateReadiness);

    private void OnToolChanged(object sender, SelectionChangedEventArgs e) => UpdateReadiness();

    private void OnInputChanged(object sender, TextChangedEventArgs e) => UpdateReadiness();

    private void UpdateReadiness()
    {
        var missing = App.Services.MissingFor(SelectedTool);
        ReadyBar.IsOpen = missing is not null;
        ReadyBar.Message = missing ?? "";
        StartButton.IsEnabled = missing is null && Directory.Exists(FolderBox.Text.Trim()) && App.Services.Hosting is not null;
    }

    private async void OnPickFolderClick(object sender, RoutedEventArgs e)
    {
        try
        {
            if (await Pickers.PickFolderAsync() is { } folder)
            {
                FolderBox.Text = folder;
            }
        }
        catch (InvalidOperationException ex)
        {
            ErrorBar.Title = "没打开选择框";
            ErrorBar.Message = ex.Message;
            ErrorBar.IsOpen = true;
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
