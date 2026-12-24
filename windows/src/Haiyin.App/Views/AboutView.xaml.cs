using System.Reflection;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class AboutView : UserControl
{
    public AboutView()
    {
        InitializeComponent();
        VersionLabel.Text = VersionText;
    }

    /// <summary>「版本 0.1.0」：取程序集信息版本，去掉 +提交哈希 后缀。</summary>
    internal static string VersionText
    {
        get
        {
            var version = typeof(AboutView).Assembly
                .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion ?? "—";
            var plus = version.IndexOf('+', StringComparison.Ordinal);
            return $"版本 {(plus >= 0 ? version[..plus] : version)} · Windows";
        }
    }
}
