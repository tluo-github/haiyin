using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

public sealed partial class WelcomePage : Page
{
    public WelcomePage()
    {
        InitializeComponent();
    }

    private void OnNewChatClick(object sender, RoutedEventArgs e) =>
        Frame.Navigate(typeof(PlaceholderPage), PlaceholderInfo.NewChat);

    private void OnSkillsClick(object sender, RoutedEventArgs e) =>
        Frame.Navigate(typeof(PlaceholderPage), PlaceholderInfo.Skills);
}
