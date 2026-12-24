using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Haiyin.App.Views;

/// <summary>一行状态：✓ / ✗ / ? + 名称 + 说明。</summary>
public sealed partial class StatusRow : UserControl
{
    public StatusRow()
    {
        InitializeComponent();
    }

    /// <param name="ok">true 成功、false 失败、null 未知。</param>
    public static StatusRow Create(bool? ok, string label, string detail)
    {
        var row = new StatusRow();
        row.LabelText.Text = label;
        row.DetailText.Text = detail;
        row.OkIcon.Visibility = ok == true ? Visibility.Visible : Visibility.Collapsed;
        row.BadIcon.Visibility = ok == false ? Visibility.Visible : Visibility.Collapsed;
        row.UnknownIcon.Visibility = ok is null ? Visibility.Visible : Visibility.Collapsed;
        return row;
    }
}
