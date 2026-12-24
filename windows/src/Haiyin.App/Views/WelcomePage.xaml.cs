using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class WelcomePage : Page
{
    public WelcomePage()
    {
        InitializeComponent();
        var ui = Microsoft.UI.Dispatching.DispatcherQueue.GetForCurrentThread();
        void OnEnvironmentChanged(object? s, EventArgs e) => ui.TryEnqueue(UpdateSetupBanner);
        Loaded += (_, _) =>
        {
            App.Services.EnvironmentChanged += OnEnvironmentChanged;
            UpdateSetupBanner();
        };
        Unloaded += (_, _) => App.Services.EnvironmentChanged -= OnEnvironmentChanged;
    }

    private void OnNewChatClick(object sender, RoutedEventArgs e) => Frame.Navigate(typeof(NewChatPage));

    private void OnSetupClick(object sender, RoutedEventArgs e) => Frame.Navigate(typeof(ToolsPage));

    /// <summary>首次启动引导：Claude Code 和 agy 都还不能用时提示去「权限与工具」。</summary>
    private void UpdateSetupBanner()
    {
        var r = App.Services.LastEnvironment;
        SetupBar.IsOpen = r is not null && !r.ClaudeReady && !r.AgyReady;
    }

    private void OnSkillsClick(object sender, RoutedEventArgs e) =>
        Frame.Navigate(typeof(PlaceholderPage), PlaceholderInfo.Skills);
}
