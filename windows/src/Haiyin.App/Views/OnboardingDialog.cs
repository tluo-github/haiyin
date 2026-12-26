using System.Globalization;
using Haiyin.Core.Setup;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>首次启动引导向导：三步可视化检查（装工具 → 官方登录 → 接 hooks），支持当场刷新检测与一键跳「权限与工具」。</summary>
internal static class OnboardingDialog
{
    internal enum Outcome
    {
        Dismissed,
        OpenTools,
        StartChat,
    }

    public static async Task<Outcome> ShowAsync(XamlRoot root, ElementTheme theme)
    {
        var outcome = Outcome.Dismissed;
        var stepsHost = new StackPanel { Spacing = 10 };
        var summary = new TextBlock { Style = Ui.Style("SecondaryTextStyle"), TextWrapping = TextWrapping.Wrap };
        var refreshing = new ProgressRing { Width = 16, Height = 16, IsActive = false, Visibility = Visibility.Collapsed };
        var refreshButton = new Button { Content = "重新检测", Style = Ui.Style("ChipButtonStyle") };

        var dialog = new ContentDialog
        {
            XamlRoot = root,
            RequestedTheme = theme,
            Title = "欢迎使用海印",
            PrimaryButtonText = "去「权限与工具」配置",
            CloseButtonText = "稍后再说",
            DefaultButton = ContentDialogButton.Primary,
        };

        void Render(CliEnvironmentReport? report)
        {
            stepsHost.Children.Clear();
            if (report is null)
            {
                summary.Text = "正在检测本机已安装的官方 AI 工具…";
                dialog.PrimaryButtonText = "去「权限与工具」配置";
                return;
            }
            var ready = OnboardingProgress.IsReady(report);
            summary.Text = ready
                ? "环境已经准备好了！现在可以直接新建对话，在海印里无黑框使用 AI。"
                : "海印只在本机托管你自己的官方 Claude Code 或 agy 订阅，不注册、不上传数据。完成下面三步即可开始：";
            dialog.PrimaryButtonText = ready ? "开始新建对话" : "去「权限与工具」配置";

            foreach (var step in OnboardingProgress.Steps(report))
            {
                var row = new Grid { ColumnSpacing = 12 };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

                var badge = new Border
                {
                    Width = 24,
                    Height = 24,
                    CornerRadius = new CornerRadius(12),
                    VerticalAlignment = VerticalAlignment.Top,
                    Margin = new Thickness(0, 2, 0, 0),
                    Style = Ui.Style(step.Done ? "OnlinePillBorderStyle" : "NeutralPillBorderStyle"),
                    Padding = new Thickness(0),
                    Child = step.Done
                        ? Ui.Icon("\uE73E", "OnlinePillTextStyle", 12)
                        : new TextBlock
                        {
                            Text = step.Number.ToString(CultureInfo.CurrentCulture),
                            Style = Ui.Style("NeutralPillTextStyle"),
                            HorizontalAlignment = HorizontalAlignment.Center,
                            VerticalAlignment = VerticalAlignment.Center,
                        },
                };
                row.Children.Add(badge);

                var text = new StackPanel { Spacing = 2 };
                text.Children.Add(new TextBlock { Text = step.Title, FontWeight = FontWeights.SemiBold });
                text.Children.Add(new TextBlock { Text = step.Detail, Style = Ui.Style("TertiaryCaptionStyle"), TextWrapping = TextWrapping.Wrap });
                Grid.SetColumn(text, 1);
                row.Children.Add(text);

                stepsHost.Children.Add(new Border
                {
                    Style = Ui.Style("WorkspaceCardStyle"),
                    Padding = new Thickness(14, 10, 14, 10),
                    Child = row,
                });
            }
        }

        async Task RefreshAsync()
        {
            refreshButton.IsEnabled = false;
            refreshing.IsActive = true;
            refreshing.Visibility = Visibility.Visible;
            try
            {
                var report = await App.Services.RefreshEnvironmentAsync();
                Render(report);
            }
            finally
            {
                refreshButton.IsEnabled = true;
                refreshing.IsActive = false;
                refreshing.Visibility = Visibility.Collapsed;
            }
        }

        refreshButton.Click += async (_, _) => await RefreshAsync();

        var foot = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        foot.Children.Add(refreshButton);
        foot.Children.Add(refreshing);

        var body = new StackPanel { Spacing = 14, MinWidth = 460 };
        body.Children.Add(summary);
        body.Children.Add(stepsHost);
        body.Children.Add(foot);
        dialog.Content = body;

        Render(App.Services.LastEnvironment);
        if (App.Services.LastEnvironment is null)
        {
            dialog.Opened += async (_, _) => await RefreshAsync();
        }

        var result = await Ui.ShowDialogAsync(dialog);
        if (result == ContentDialogResult.Primary)
        {
            outcome = App.Services.LastEnvironment is { } r && OnboardingProgress.IsReady(r)
                ? Outcome.StartChat
                : Outcome.OpenTools;
        }
        return outcome;
    }
}
