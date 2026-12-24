using Haiyin.App.Services;
using Microsoft.UI.Xaml;

namespace Haiyin.App;

public partial class App : Application
{
    private MainWindow? _window;

    public App()
    {
        InitializeComponent();
    }

    internal static AppServices Services { get; private set; } = null!;

    internal static MainWindow? MainWindow => (Current as App)?._window;

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        Services = AppServices.Create();
        _window = new MainWindow();
        _window.Closed += (_, _) => Services.Dispose();
        _window.Activate();
        Services.Account.Start();
        _ = Task.Run(() =>
        {
            try
            {
                Services.DeployCli();
            }
#pragma warning disable CA1031 // 部署失败不影响启动，下次再试
            catch (Exception ex)
#pragma warning restore CA1031
            {
                System.Diagnostics.Debug.WriteLine($"haiyin.exe 部署失败：{ex.GetType().Name}");
            }
            return Services.RefreshEnvironmentAsync();
        });
    }
}
