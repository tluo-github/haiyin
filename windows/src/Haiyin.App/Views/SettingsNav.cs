using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media.Animation;

namespace Haiyin.App.Views;

/// <summary>设置各页共用的左侧导航（通用 / 工作区 / 角色 / 权限与工具）。</summary>
public sealed partial class SettingsNav : UserControl
{
    private static readonly (Type Page, string Glyph, string Label)[] Items =
    [
        (typeof(SettingsPage), "\uE9E9", "通用"),
        (typeof(WorkspacesPage), "\uE8B7", "工作区"),
        (typeof(RolesPage), "\uE81E", "角色"),
        (typeof(ToolsPage), "\uEA18", "权限与工具"),
    ];

    public SettingsNav()
    {
        Loaded += (_, _) => Build();
    }

    private void Build()
    {
        DependencyObject? parent = this;
        while (parent is not null and not Page)
        {
            parent = Microsoft.UI.Xaml.Media.VisualTreeHelper.GetParent(parent);
        }
        if (parent is not Page page)
        {
            return;
        }
        var list = new StackPanel { Spacing = 4, Padding = new Thickness(12, 18, 12, 12) };
        list.Children.Add(new TextBlock { Text = "偏好与配置", Style = Ui.Style("SectionHeaderTextStyle"), Margin = new Thickness(12, 0, 0, 6) });
        foreach (var (type, glyph, label) in Items)
        {
            var current = page.GetType() == type;
            var row = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 12 };
            row.Children.Add(Ui.Icon(glyph, current ? "DoneIconStyle" : "WorkspaceIconDefaultStyle", 16));
            row.Children.Add(new TextBlock { Text = label, FontSize = 14, FontWeight = current ? FontWeights.SemiBold : FontWeights.Normal });
            var button = new Button { Content = row, Style = Ui.Style(current ? "SettingsNavSelectedStyle" : "SettingsNavStyle") };
            Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(button, label);
            button.Click += (_, _) =>
            {
                if (!current)
                {
                    page.Frame?.Navigate(type, null, new SuppressNavigationTransitionInfo());
                }
            };
            list.Children.Add(button);
        }
        Content = new Border { Style = Ui.Style("SettingsNavPaneStyle"), Child = list };
    }
}
