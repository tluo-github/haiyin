using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

namespace Haiyin.App.Views;

/// <summary>尚未实现的页面：标题、图标、说明与计划落地的任务编号。</summary>
internal sealed record PlaceholderInfo(string Title, string Glyph, string Description, string Milestone)
{
    public static readonly PlaceholderInfo Wechat = new(
        "微信流", "\uE8BD", "识别「文档\\微信流」里的聊天导出，按群名记住技能，同一聊天增量续聊。", "W06 接入");
}

public sealed partial class PlaceholderPage : Page
{
    public PlaceholderPage()
    {
        InitializeComponent();
    }

    protected override void OnNavigatedTo(NavigationEventArgs e)
    {
        base.OnNavigatedTo(e);
        if (e.Parameter is PlaceholderInfo info)
        {
            PageIcon.Glyph = info.Glyph;
            PageTitle.Text = info.Title;
            PageDescription.Text = info.Description;
            PageMilestone.Text = info.Milestone;
        }
    }
}
