using Haiyin.Core.Transcripts;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>步骤清单的一行：状态图标 + 标题（完成的变灰划线，进行中的加粗）。</summary>
internal static class StepRows
{
    public static Grid Row(SessionStep step)
    {
        var (glyph, iconStyle, status) = step.Status switch
        {
            SessionStepStatus.Done => ("\uE73E", "SuccessIconStyle", "已完成"),
            SessionStepStatus.InProgress => ("\uE768", "WorkspaceIconDefaultStyle", "进行中"),
            SessionStepStatus.Skipped => ("\uE738", null, "已跳过"),
            SessionStepStatus.Failed => ("\uE711", "CriticalIconStyle", "失败"),
            _ => ("\uE739", null, "待办"),
        };
        var row = new Grid { ColumnSpacing = 8 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(14) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var icon = Ui.Icon(glyph, iconStyle, 11);
        icon.VerticalAlignment = VerticalAlignment.Top;
        icon.Margin = new Thickness(0, 3, 0, 0);
        row.Children.Add(icon);
        var finished = step.Status is SessionStepStatus.Done or SessionStepStatus.Skipped;
        var text = new TextBlock
        {
            Text = step.Title,
            FontSize = 12.5,
            TextWrapping = TextWrapping.Wrap,
            TextDecorations = finished ? Windows.UI.Text.TextDecorations.Strikethrough : Windows.UI.Text.TextDecorations.None,
        };
        if (finished)
        {
            text.Style = Ui.Style("SecondaryTextStyle");
        }
        if (step.Status == SessionStepStatus.InProgress)
        {
            text.FontWeight = Microsoft.UI.Text.FontWeights.SemiBold;
        }
        AutomationProperties.SetName(text, $"{status}：{step.Title}");
        Grid.SetColumn(text, 1);
        row.Children.Add(text);
        return row;
    }
}
