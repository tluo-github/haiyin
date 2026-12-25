using System.Globalization;
using Haiyin.Core.Accounts;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Documents;
using Microsoft.UI.Xaml.Shapes;

namespace Haiyin.App.Views;

/// <summary>一条额度（与 Mac 端相同）：名称与已用百分比、20 段进度条（竖线是时间走到哪了）、还有多久重置。</summary>
internal static class QuotaBar
{
    private const int Segments = 20;

    public static FrameworkElement Create(QuotaWindow quota, DateTimeOffset now)
    {
        var hot = quota.UsedPercent >= 90;
        var warm = quota.UsedPercent >= 75;
        var panel = new StackPanel { Spacing = 6 };

        var head = new Grid();
        head.Children.Add(new TextBlock { Text = quota.Label, Style = Ui.Style("SecondaryTextStyle"), FontSize = 13 });
        var percent = new TextBlock
        {
            Text = string.Format(CultureInfo.CurrentCulture, "{0:0.#}%", quota.UsedPercent),
            FontWeight = FontWeights.SemiBold,
            FontSize = 13.5,
            HorizontalAlignment = HorizontalAlignment.Right,
        };
        if (hot)
        {
            percent.Style = Ui.Style("ErrorTextStyle");
        }
        head.Children.Add(percent);
        panel.Children.Add(head);

        var filled = quota.UsedPercent <= 0 ? 0 : Math.Max(1, (int)Math.Round(Math.Min(quota.UsedPercent, 100) / 100 * Segments));
        var bar = new Grid { ColumnSpacing = 3, VerticalAlignment = VerticalAlignment.Center };
        for (var i = 0; i < Segments; i++)
        {
            bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            var segment = new Rectangle { Height = 6, RadiusX = 3, RadiusY = 3, Style = Ui.Style(i >= filled ? "QuotaTrackStyle" : hot ? "QuotaHotStyle" : warm ? "QuotaWarmStyle" : "QuotaFillStyle") };
            Grid.SetColumn(segment, i);
            bar.Children.Add(segment);
        }
        var track = new Grid { Height = 14 };
        track.Children.Add(bar);
        if (quota.Elapsed(now) is { } elapsed)
        {
            var marker = new Grid();
            marker.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(elapsed, GridUnitType.Star) });
            marker.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1 - elapsed, GridUnitType.Star) });
            marker.Children.Add(new Rectangle { Width = 1.5, HorizontalAlignment = HorizontalAlignment.Right, Style = Ui.Style("QuotaMarkerStyle") });
            track.Children.Add(marker);
            ToolTipService.SetToolTip(track, string.Format(CultureInfo.CurrentCulture, "已用 {0:0.#}%，时间过了 {1:0}%", quota.UsedPercent, elapsed * 100));
        }
        panel.Children.Add(track);

        var foot = new TextBlock { Style = Ui.Style("TertiaryCaptionStyle"), FontSize = 12.5 };
        if (quota.ResetsAt is { } reset)
        {
            foot.Inlines.Add(new Run { Text = "还有 " });
            foot.Inlines.Add(new Run { Text = QuotaWindow.FormatRemaining(reset - now), FontWeight = FontWeights.SemiBold, Foreground = Ui.LinkBrush });
            foot.Inlines.Add(new Run { Text = " · " + ResetText(reset.ToLocalTime(), now.ToLocalTime()) });
        }
        else
        {
            foot.Text = quota.UsedPercent <= 0 ? "还没开始用" : "没给出重置时间";
        }
        panel.Children.Add(foot);
        return panel;
    }

    private static string ResetText(DateTimeOffset at, DateTimeOffset now)
    {
        var time = at.ToString("HH:mm", CultureInfo.InvariantCulture);
        if (at.Date == now.Date)
        {
            return time;
        }
        // 周一为一周的开始
        static DateTime Monday(DateTime d) => d.Date.AddDays(-(((int)d.DayOfWeek + 6) % 7));
        var weeks = (Monday(at.Date) - Monday(now.Date)).Days / 7;
        var day = "日一二三四五六"[(int)at.DayOfWeek];
        return weeks switch { 0 => $"本周{day} {time}", 1 => $"下周{day} {time}", _ => at.ToString("M月d日 HH:mm", CultureInfo.InvariantCulture) };
    }
}
