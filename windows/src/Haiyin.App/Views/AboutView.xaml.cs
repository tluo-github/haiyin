using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class AboutView : UserControl
{
    public AboutView()
    {
        InitializeComponent();
        VersionLabel.Text = VersionText;
    }

    /// <summary>「版本 1.6.0」：取程序集信息版本，去掉 +提交哈希 后缀。</summary>
    internal static string VersionText => $"版本 {Services.AppInfo.Version} · Windows";
}
