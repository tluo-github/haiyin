using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Navigation;

namespace Haiyin.App.Views;

/// <summary>尚未实现的页面：标题、图标、说明与计划落地的任务编号。</summary>
internal sealed record PlaceholderInfo(string Title, string Glyph, string Description, string Milestone)
{
    public static readonly PlaceholderInfo NewChat = new(
        "对话", "", "选文件夹、选 Claude Code 或 agy，就能在这里直接对话；拖入文件、点卡片作答也在这里。", "W03 · W04 接入");

    public static readonly PlaceholderInfo Skills = new(
        "技能与卡片", "", "兼容 SKILL.md 与快捷卡片，一键分发给本机的 AI CLI，无需管理员权限。", "W05 接入");

    public static readonly PlaceholderInfo Wechat = new(
        "微信流", "", "识别「文档\\微信流」里的聊天导出，按群名记住技能，同一聊天增量续聊。", "W06 接入");

    public static readonly PlaceholderInfo Account = new(
        "总持账号", "", "登录后与知量共用账号，并同步每日 Token 统计；不登录时海印完全离线运行。", "W02 接入");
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
